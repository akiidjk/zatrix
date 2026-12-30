//! Asks before devices are signed out, and then for what the server wants to know first: the password,
//! or a step in the browser. It submits its own worker actions and consumes their outcomes.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const Dialog = @import("Dialog.zig");
const MessageText = @import("MessageText.zig");
const Device = @import("Devices.zig").Device;
const RemoveDevices = @This();
const Text = []const u8;

pub const Env = struct {
    worker: *Inbox.Worker,
    user_id: Text,
};

const Item = struct { id: Text, name: Text };

/// What the dialog keeps of the devices and of the server. Wiped when freed.
arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa),
/// Exactly these are removed, whatever the list behind the dialog says by then. Empty while it is closed.
items: []const Item = &.{},
stage: enum { confirm, password, browser, unsupported } = .confirm,
/// The login session of the server, which the next request continues.
session: ?Text = null,
/// The page of the `browser` stage.
url: Text = "",
password: ui.TextBuffer = .{},
running: ?u64 = null,
failure_buf: [256]u8 = undefined,
failure: ?Text = null,
/// Of the last frame, for the texts that are kept.
locale: i18n.Locale = .en,

pub fn isOpen(self: *const RemoveDevices) bool {
    return self.items.len > 0;
}

/// Opens the dialog for the devices of `ids`, which `devices` describes.
pub fn open(self: *RemoveDevices, devices: []const Device, ids: []const Text) void {
    self.close();
    const a = self.arena.allocator();
    const items = a.alloc(Item, ids.len) catch return;
    for (items, ids) |*item, id| {
        const name = for (devices) |device| {
            if (std.mem.eql(u8, device.device_id, id)) break device.name();
        } else id;
        item.* = .{
            .id = a.dupe(u8, id) catch return,
            .name = a.dupe(u8, name) catch return,
        };
    }
    self.items = items;
}

/// Forgets everything. The answer of a request that still runs is then not for this dialog.
pub fn close(self: *RemoveDevices) void {
    self.wipePassword();
    self.password.deinit();
    self.arena.deinit();
    self.* = .{};
}

pub const deinit = close;

fn wipePassword(self: *RemoveDevices) void {
    std.crypto.secureZero(u8, self.password.buf.allocatedSlice());
    self.password.clear();
}

fn say(self: *RemoveDevices, comptime format: Text, args: anytype) void {
    self.failure = self.locale.bufPrint(&self.failure_buf, format, args) catch self.locale.t("That did not work.");
}

fn submit(self: *RemoveDevices, env: Env) void {
    if (self.running != null) return;
    const auth: ?matrix.uia.UiaAuth = switch (self.stage) {
        .confirm => null,
        .password => if (self.password.text().len == 0) return else .{ .password = .{ .user = env.user_id, .password = self.password.text(), .session = self.session } },
        .browser => .{ .session_only = .{ .session = self.session orelse return } },
        .unsupported => return,
    };
    self.failure = null;
    defer self.wipePassword();
    var ids: std.ArrayList(Text) = .empty;
    defer ids.deinit(session_mod.zeroing_gpa);
    for (self.items) |item| ids.append(session_mod.zeroing_gpa, item.id) catch return self.say(i18n.mark("Not enough memory."), .{});
    self.running = env.worker.submit(.{ .remove_devices = .{ .device_ids = ids.items, .auth = auth } });
    if (self.running == null) self.say(i18n.mark("The request could not be queued."), .{});
}

/// True if the action was from the dialog as it is now. Closes it once the devices are gone.
pub fn complete(self: *RemoveDevices, action: *const Inbox.Action) bool {
    if (self.running == null or self.running != action.id) return false;
    self.running = null;
    switch (action.outcome.?) {
        .done => self.close(),
        .challenge => |challenge| {
            const a = self.arena.allocator();
            self.session = if (challenge.session) |session| a.dupe(u8, session) catch null else null;
            self.stage = switch (challenge.stage) {
                .password => .password,
                .browser => |url| stage: {
                    self.url = a.dupe(u8, url) catch break :stage .unsupported;
                    break :stage .browser;
                },
                .unsupported => .unsupported,
            };
            if (self.stage == .password) self.password.focus();
            if (challenge.refused) switch (self.stage) {
                .password => self.say(i18n.mark("Wrong password. Enter it again."), .{}),
                else => self.say(i18n.mark("The step in the browser is not finished yet. Finish it there, and then continue."), .{}),
            };
        },
        .failed => |failure| switch (failure.kind) {
            .rate_limited => if (failure.retry_after_ms) |ms|
                self.say(i18n.mark("Too many requests. Try again in {d} s."), .{std.math.divCeil(u64, ms, 1000) catch unreachable})
            else
                self.say(i18n.mark("Too many requests. Try again later."), .{}),
            .offline => self.say(i18n.mark("You are offline. Try again once the connection is back."), .{}),
            .network => self.say(i18n.mark("The connection broke, so they may be removed already. The list of your devices is read again."), .{}),
            else => |kind| self.say(i18n.mark("That did not work: {s}."), .{self.locale.tr(kind.text())}),
        },
        else => self.say(i18n.mark("That did not work."), .{}),
    }
    return true;
}

pub fn view(self: *RemoveDevices, c: *ui.Context, sys: design.System, env: Env) void {
    self.locale = sys.locale;
    const count = self.items.len;
    const is_running = self.running != null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "remove-devices",
        .title = if (count == 1) sys.t("Remove this device?") else sys.fmt(c, "Remove {d} devices?", .{count}),
        .busy = is_running,
        // Copied, like the names below: closing the dialog frees them before the frame is drawn.
        .failure = if (self.failure) |text| c.print("{s}", .{text}) else null,
    });
    defer dialog.end();
    var confirmed = false;
    switch (self.stage) {
        .confirm => words(c, sys, if (count == 1)
            sys.t("It is signed out at once. Encrypted messages that only it can read are lost.")
        else
            sys.t("They are signed out at once. Encrypted messages that only they can read are lost.")),
        .password => {
            words(c, sys, sys.t("The server asks for your password first."));
            confirmed = sys.field(c, &self.password, sys.t("Account password"), sys.t("Password of your account"), true);
        },
        .browser => {
            words(c, sys, sys.t("The server asks you to confirm this in the browser. Come back when you are done, and then continue."));
            const row = ui.div(c).row().wFull();
            defer row.end();
            if (ui.button(c, sys.t("Open in browser"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true, .disabled = is_running }).clicked) {
                self.failure = null;
                if (!MessageText.open_url(self.url)) self.say(i18n.mark("The browser could not be opened."), .{});
                c.changed = true;
            }
        },
        .unsupported => words(c, sys, sys.t("This server asks for a step that Zatrix does not support. Remove them in another Matrix client, or on the website of your homeserver.")),
    }
    for (self.items) |item| {
        ui.key(c, c.print("rm:{s}", .{item.id}));
        const box = ui.div(c).column().wFull().gap(2);
        defer box.end();
        ui.text(c, c.print("{s}", .{design.clip(item.name)}), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        // Without a name, the ID stands for it.
        if (!std.mem.eql(u8, item.name, item.id)) ui.text(c, c.print("{s}", .{design.clip(item.id)}), .{ .size = sys.size(.label), .mono = true, .color = sys.tokens.on_surface_variant, .wrap = true });
    }

    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (self.stage != .unsupported) {
        const label: Text = if (is_running) sys.t("Removing…") else if (self.stage == .browser) sys.t("Continue") else if (count == 1) sys.t("Remove device") else sys.fmt(c, "Remove {d} devices", .{count});
        const is_empty = self.stage == .password and self.password.text().len == 0;
        if (ui.button(c, label, .{ .variant = .danger, .size = sys.size(.body), .focusable = true, .disabled = is_running or is_empty }).clicked) confirmed = true;
    }
    if (dialog.closed) {
        self.close();
        c.changed = true;
    } else if (confirmed) {
        self.submit(env);
        c.changed = true;
    }
}

fn words(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
}
