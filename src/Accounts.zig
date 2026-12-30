//! All signed-in accounts and which of them has the window. Each is a `State` of its own, which keeps
//! syncing behind the others. Everything here runs on the UI thread, except what says otherwise.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const desktop = @import("main.zig");
const session_mod = @import("session.zig");
const SecretStore = @import("SecretStore.zig");
const Notify = @import("notify.zig");
const DeepLink = @import("client/DeepLink.zig");
const NativeEngine = @import("calls/NativeEngine.zig");
const AccountMenu = @import("ui/AccountMenu.zig");
const Counts = @import("ui/Tray.zig").Counts;
const State = desktop.State;
const Accounts = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Each has a connection and a cache of its own.
pub const max = 8;

io: std.Io,
/// For the secret store, which outlives any slot.
data_root: Text = "",
/// Never empty after `addFirst`. Jobs and callbacks point into a slot, so it does not move.
slots: std.ArrayList(*State) = .empty,
/// Index of the one that has the window.
active: usize = 0,
/// The serial of the one that had it before.
previous: u32 = 0,
last_serial: u32 = 0,
/// What had the keyboard when an account left the window, by serial.
focused: std.AutoHashMapUnmanaged(u32, u64) = .empty,
/// A link from outside, until it is clear which account it is for.
link: DeepLink.Pending = .{},
/// The active account of the saved record, on its way to the keyring.
saving: ?struct { future: std.Io.Future(void), id: session_mod.Identity } = null,
is_saved: std.atomic.Value(bool) = .init(false),
wants_saving: bool = false,
/// Of calls, in a build and on a system that has them. One account at a time uses it.
native: NativeEngine = .{ .io = undefined },
/// `woken` is on its way.
is_waking: std.atomic.Value(bool) = .init(false),
/// The slots are going. What was on its way to the UI thread finds nothing.
is_closed: bool = false,
/// Tests have a UI thread of their own.
on_main: *const @TypeOf(nanoui.App.onMain) = nanoui.App.onMain,
/// A timer for `notified` runs.
is_asking_again: bool = false,

/// The slot that restores the saved accounts, or shows the sign-in.
pub fn addFirst(self: *Accounts) error{OutOfMemory}!*State {
    std.debug.assert(self.slots.items.len == 0);
    return self.add();
}

fn add(self: *Accounts) error{OutOfMemory}!*State {
    const state = try gpa.create(State);
    errdefer gpa.destroy(state);
    try self.slots.append(gpa, state);
    self.last_serial += 1;
    state.* = .{ .io = self.io, .serial = self.last_serial };
    // NanoUI keeps pictures by key, also those that wait to be sent.
    state.workspace.staged_count = @as(u64, self.last_serial) << 32;
    state.workspace.notifications.is_shared = true;
    if (self.slots.items.len > 1) {
        const from = self.current();
        state.restore_checked = true;
        state.data_root = from.data_root;
        state.secret_store = from.secret_store;
        state.system_locale = from.system_locale;
        state.os = from.os;
        state.is_dark = from.is_dark;
        state.tray = from.tray;
        state.workspace.notifications.adapter = from.workspace.notifications.adapter;
        state.workspace.calls.opener = from.workspace.calls.opener;
        state.workspace.calls.wake = from.workspace.calls.wake;
        state.workspace.worker.wake = from.workspace.worker.wake;
        const spelling = &from.workspace.spelling;
        state.workspace.spelling = .{ .opener = spelling.opener, .system_tag = spelling.system_tag, .system_tag_len = spelling.system_tag_len };
        share(from, state);
    }
    return state;
}

/// What the user of this computer chose holds for every account.
fn share(from: *const State, to: *State) void {
    to.store_state = from.store_state;
    to.forced_theme = from.forced_theme;
    to.gallery.preset = from.gallery.preset;
    to.workspace.customization = from.workspace.customization;
    to.workspace.settings.choose(from.workspace.settings.choices());
    to.workspace.settings.save_failed = from.workspace.settings.save_failed;
}

pub fn current(self: *const Accounts) *State {
    return self.slots.items[self.active];
}

/// Ends the jobs of every account before anything that they use goes away.
pub fn deinit(self: *Accounts) void {
    self.is_closed = true;
    if (self.saving) |*saving| {
        saving.future.await(self.io);
        freeIdentity(saving.id);
    }
    Notify.events.listen(null);
    const adapter = if (self.slots.items.len > 0) self.current().workspace.notifications.adapter else Notify.unavailable;
    for (self.slots.items) |state| {
        state.deinit();
        gpa.destroy(state);
    }
    self.slots.deinit(gpa);
    self.focused.deinit(gpa);
    adapter.stop(self.io);
    self.native.deinit();
    if (self.native.path) |path| gpa.free(path);
    self.link.clear();
}

pub fn uiView(self: *Accounts) ui.View {
    var v = ui.View.init(self, view);
    v.after_frame = struct {
        fn call(p: *anyopaque, c: *ui.Context) void {
            const accounts: *Accounts = @ptrCast(@alignCast(p));
            accounts.current().afterFrame(c);
        }
    }.call;
    return v;
}

pub fn view(self: *Accounts, c: *ui.Context) void {
    const window_active = c.input.window_active;
    defer c.input.window_active = window_active;
    self.current().hideInput(c);
    for (self.slots.items) |state| state.settleRequests();
    self.adoptRestored(c);
    self.replaceOlderLogins(c);
    self.shareEvents();
    for (self.slots.items) |state| state.step(c);
    self.removeVacant(c);
    self.followRequests(c);
    self.routeLink(c);
    self.saveActive(c);
    self.settleCalls();
    for (self.slots.items, 0..) |state, i| {
        if (i == self.active) continue;
        state.workspace.settings.choose(self.current().workspace.settings.choices());
        if (state.pending == null and state.leaving == null) if (state.session) |*s| state.workspace.background(c, self.io, s);
    }
    self.fillMenu(c);
    self.current().draw(c);
}

fn indexOf(self: *const Accounts, serial: u32) ?usize {
    return for (self.slots.items, 0..) |state, i| {
        if (state.serial == serial) break i;
    } else null;
}

fn find(self: *const Accounts, id: ?session_mod.Identity, except: ?*const State) ?usize {
    const wanted = id orelse return null;
    return for (self.slots.items, 0..) |state, i| {
        if (state == except) continue;
        if (wanted.eql(session_mod.Identity.of(if (state.session) |*s| s else continue) orelse continue)) break i;
    } else null;
}

/// Gives the other saved accounts a slot each.
fn adoptRestored(self: *Accounts, c: *ui.Context) void {
    // Slots that come here have none to give.
    for (0..self.slots.items.len) |i| {
        const state = self.slots.items[i];
        // The job still writes them.
        if (state.pending != null) continue;
        for (state.others.list.items) |*account| {
            if (self.slots.items.len < max and self.find(.of(&account.session), null) == null) if (self.add()) |slot| {
                slot.resumeAccount(account.*);
                c.changed = true;
                continue;
            } else |_| {};
            account.deinit(gpa);
        }
        state.others.list.clearAndFree(gpa);
    }
}

/// The server, or the keyring on another try, can give a device that is signed in here already. Before
/// `step`, as two workers must never have the same files.
fn replaceOlderLogins(self: *Accounts, c: *ui.Context) void {
    var i: usize = 0;
    while (i < self.slots.items.len) {
        const state = self.slots.items[i];
        i += 1;
        if (state.session != null) state.is_adding = false;
        if (!state.is_new_login) continue;
        state.is_new_login = false;
        const old_at = self.find(session_mod.Identity.of(if (state.session) |*s| s else continue), state) orelse continue;
        const old = self.slots.items[old_at];
        if (old.remembered and !state.remembered) {
            state.remembered = true;
            state.workspace.worker.pending_token_save = true;
        }
        old.cancelRequest();
        if (!state.workspace.worker.verified) if (old.session) |*running| {
            // The record can be behind the session that runs, whose tokens the server gave last.
            old.workspace.resetSession(self.io, c);
            std.mem.swap(@TypeOf(running.*), running, &state.session.?);
            std.mem.swap(?session_mod.OAuth, &old.oauth, &state.oauth);
            state.workspace.worker.pending_token_save = true;
        };
        self.remove(c, old_at);
        // The next one moved here.
        if (old_at < i) i -= 1;
    }
}

fn remove(self: *Accounts, c: *ui.Context, index: usize) void {
    std.debug.assert(index != self.active);
    const state = self.slots.orderedRemove(index);
    if (index < self.active) self.active -= 1;
    _ = self.focused.remove(state.serial);
    state.forgetView(c);
    state.deinit();
    gpa.destroy(state);
}

/// Drops the slots of accounts that signed out, and shows another one if the window is empty now.
fn removeVacant(self: *Accounts, c: *ui.Context) void {
    const state = self.current();
    if (state.wants_back) {
        state.wants_back = false;
        state.cancelRequest();
        if (state.session == null) {
            state.is_adding = false;
            // Why it did not work matters no more.
            state.message = null;
        }
    }
    if (state.isVacant()) if (self.findShown()) |next| {
        const to = self.slots.items[next];
        if (state.workspace.link.get()) |text| to.workspace.link.hold(text);
        self.show(c, next);
    };
    var i = self.slots.items.len;
    while (i > 0) {
        i -= 1;
        const slot = self.slots.items[i];
        if (i == self.active or !slot.isVacant()) continue;
        if (slot.message) |message| {
            // One at a time, so that none is missed. The next waits in its slot.
            if (self.current().farewell != null) continue;
            self.current().setFarewell(slot.last_user, message);
            slot.message = null;
            c.changed = true;
        }
        // First its notifications are closed.
        if (!slot.workspace.notifications.isBusy()) self.remove(c, i);
    }
}

/// The account that had the window before, or any other.
fn findShown(self: *const Accounts) ?usize {
    if (self.indexOf(self.previous)) |i| if (i != self.active and self.slots.items[i].session != null) return i;
    return for (self.slots.items, 0..) |state, i| {
        if (i != self.active and state.session != null) break i;
    } else null;
}

/// Gives the window to another account. The one before goes on without it.
fn show(self: *Accounts, c: *ui.Context, index: usize) void {
    if (index == self.active) return;
    const from = self.current();
    const to = self.slots.items[index];
    from.workspace.leaveView(c);
    self.focused.put(gpa, from.serial, c.focus) catch {};
    c.focus = self.focused.get(to.serial) orelse 0;
    share(from, to);
    // Only the account with the window writes them.
    to.preferences = from.preferences;
    from.preferences = .{};
    if (from.is_adding) {
        from.cancelRequest();
        from.is_adding = false;
        from.message = null;
    }
    self.previous = from.serial;
    self.active = index;
    if (to.tray) |tray| tray.setup = &to.workspace.setup;
    self.wants_saving = to.remembered;
    c.changed = true;
}

/// What the menu, a notification or the button of a banner asked for.
fn followRequests(self: *Accounts, c: *ui.Context) void {
    const state = self.current();
    const request = state.workspace.accounts.request;
    state.workspace.accounts.request = null;
    if (!state.canLeave()) return;
    if (request) |wanted| switch (wanted) {
        .show => |serial| if (self.indexOf(serial)) |i| if (self.slots.items[i].session != null) self.show(c, i),
        .add => if (self.slots.items.len < max) {
            const slot = self.add() catch return;
            slot.is_adding = true;
            self.show(c, self.slots.items.len - 1);
        },
    };
    const clicked = for (self.slots.items, 0..) |slot, i| {
        if (i != self.active and slot.workspace.notifications.target != null) break i;
    } else return;
    for (self.slots.items, 0..) |slot, i| if (i != clicked) slot.workspace.notifications.forgetTarget();
    if (self.slots.items[clicked].session != null) self.show(c, clicked);
}

/// A link from outside opens in the account on the screen, unless only one other account is in its room.
fn routeLink(self: *Accounts, c: *ui.Context) void {
    const text = self.link.get() orelse return;
    const state = self.current();
    if (state.pending_kind == .restore) return;
    // What the others know shows at once, from their caches.
    for (self.slots.items) |slot| if (slot.session != null and slot.pending == null) {
        const worker = &slot.workspace.worker;
        if (!worker.loaded and !worker.storage_failed) return c.frameIn(0.05);
    };
    if (self.findLinked(c, text)) |i| {
        if (!state.canLeave()) return;
        self.show(c, i);
    }
    self.current().workspace.link.hold(text);
    self.link.clear();
    c.changed = true;
}

fn findLinked(self: *const Accounts, c: *ui.Context, text: Text) ?usize {
    const target = (DeepLink.parse(c.alloc(), text) catch return null).target;
    if (target != .room or self.current().workspace.knowsRoom(target.room)) return null;
    var found: ?usize = null;
    for (self.slots.items, 0..) |slot, i| if (slot.session != null and slot.workspace.knowsRoom(target.room)) {
        if (found != null) return null;
        found = i;
    };
    return found;
}

/// One call at a time, over all accounts.
fn settleCalls(self: *Accounts) void {
    const busy = for (self.slots.items) |state| {
        if (state.workspace.calls.isBusy()) break state;
    } else null;
    for (self.slots.items, 0..) |state, i| {
        const calls = &state.workspace.calls;
        calls.is_elsewhere = busy != null and busy != state;
        if (i != self.active) calls.release(self.io);
    }
}

fn fillMenu(self: *Accounts, c: *ui.Context) void {
    for (self.slots.items) |state| state.workspace.accounts.entries = &.{};
    const menu = &self.current().workspace.accounts;
    menu.others = .{};
    menu.call = null;
    menu.can_add = self.slots.items.len < max;
    var entries: std.ArrayList(AccountMenu.Entry) = .empty;
    for (self.slots.items, 0..) |state, i| {
        const user_id = if (state.session) |s| s.user_id else continue;
        const workspace = &state.workspace;
        entries.append(c.alloc(), .{ .serial = state.serial, .user_id = user_id, .counts = workspace.counts, .is_current = i == self.active }) catch return;
        if (i == self.active) continue;
        menu.others.add(workspace.counts.unread, workspace.counts.mentions);
        const is_ringing = workspace.calls.call.isRinging();
        // The call that runs matters more than one that cannot be answered beside it.
        if (workspace.calls.isBusy() or is_ringing and menu.call == null) menu.call = .{ .serial = state.serial, .user_id = user_id, .is_ringing = is_ringing and !workspace.calls.isBusy() };
    }
    menu.entries = entries.items;
}

/// The next start shows the account that was shown last. The keyring can take its time.
fn saveActive(self: *Accounts, c: *ui.Context) void {
    if (self.saving) |*saving| {
        if (!self.is_saved.load(.acquire)) return c.frameIn(0.1);
        saving.future.await(self.io);
        freeIdentity(saving.id);
        self.saving = null;
    }
    if (!self.wants_saving) return;
    self.wants_saving = false;
    const state = self.current();
    const id = cloneIdentity(session_mod.Identity.of(if (state.session) |*s| s else return) orelse return) catch return;
    self.is_saved.store(false, .monotonic);
    const future = self.io.concurrent(runSave, .{ self.io, state.secret_store, id, &self.is_saved }) catch return freeIdentity(id);
    self.saving = .{ .future = future, .id = id };
}

fn runSave(io: std.Io, store: SecretStore, id: session_mod.Identity, done: *std.atomic.Value(bool)) void {
    defer done.store(true, .release);
    // Then the next start shows another account first, which harms nothing.
    session_mod.saveActive(store, io, session_mod.zeroing_gpa, id) catch {};
}

fn cloneIdentity(id: session_mod.Identity) error{OutOfMemory}!session_mod.Identity {
    const base_url = try gpa.dupe(u8, id.base_url);
    errdefer gpa.free(base_url);
    const user_id = try gpa.dupe(u8, id.user_id);
    errdefer gpa.free(user_id);
    return .{ .base_url = base_url, .user_id = user_id, .device_id = try gpa.dupe(u8, id.device_id) };
}

fn freeIdentity(id: session_mod.Identity) void {
    gpa.free(id.base_url);
    gpa.free(id.user_id);
    gpa.free(id.device_id);
}

/// Links that the system asks the app to open.
pub fn openUrls(ctx: ?*anyopaque, urls: []const []const u8) void {
    const self: *Accounts = @ptrCast(@alignCast(ctx.?));
    if (self.link.holdLast(urls)) self.raise();
}

/// Zatrix was started again, with a link or an empty text. The window comes to the front either way.
pub fn startedAgain(ctx: *anyopaque, link: []const u8) void {
    const self: *Accounts = @ptrCast(@alignCast(ctx));
    _ = self.link.holdLast(&.{link});
    self.raise();
}

/// Settings… of the menu bar on macOS.
pub fn askSettings(ctx: ?*anyopaque) void {
    const self: *Accounts = @ptrCast(@alignCast(ctx.?));
    self.current().wants_settings = true;
    self.raise();
}

fn raise(self: *Accounts) void {
    if (self.current().tray) |tray| tray.raise();
}

/// Each account knows its own notifications, so every one of them gets to see each event.
fn shareEvents(self: *Accounts) void {
    const adapter = self.current().workspace.notifications.adapter;
    while (adapter.poll()) |event| {
        for (self.slots.items) |state| state.workspace.notifications.events.push(event);
    }
}

/// From any thread.
pub fn wakeForNotification(ctx: *anyopaque) void {
    _ = nanoui.App.onMain(ctx, notified);
}

/// A covered or hidden window may draw no frame, so a click on a notification does not wait for one.
pub fn notified(ctx: ?*anyopaque) callconv(.c) void {
    const self: *Accounts = @ptrCast(@alignCast(ctx.?));
    self.shareEvents();
    var is_waiting = false;
    var is_wanted = false;
    for (self.slots.items) |state| {
        if (state.workspace.notifications.takeWindowWish(self.io)) |wanted| is_wanted = is_wanted or wanted else is_waiting = true;
    }
    if (is_wanted) self.raise();
    // Asks again once the running calls are over.
    if (!is_waiting or self.is_asking_again) return;
    self.is_asking_again = true;
    nanoui.App.after(50, ctx, struct {
        fn call(again: ?*anyopaque) callconv(.c) void {
            const accounts: *Accounts = @ptrCast(@alignCast(again.?));
            accounts.is_asking_again = false;
            notified(again);
        }
    }.call);
}

/// From any thread, once what the UI thread looks for is stored: a job is done, or the engine of a call has
/// news. Many events make one call.
pub fn wake(ctx: ?*anyopaque) void {
    const self: *Accounts = @ptrCast(@alignCast(ctx.?));
    if (self.is_waking.swap(true, .acq_rel)) return;
    if (!self.on_main(ctx, woken)) self.is_waking.store(false, .release);
}

/// A hidden window may draw no frame, and a call goes on there too.
fn woken(ctx: ?*anyopaque) callconv(.c) void {
    const self: *Accounts = @ptrCast(@alignCast(ctx.?));
    // Before anything is read, and as an exchange: it sees what was stored before the wakes that found it set.
    _ = self.is_waking.swap(false, .acq_rel);
    if (self.is_closed) return;
    for (self.slots.items) |state| state.workspace.pollCalls(self.io);
    // `requestFrameFromAnyThread` of a context does nothing on Linux and Windows.
    if (self.current().tray) |tray| tray.redraw();
}
