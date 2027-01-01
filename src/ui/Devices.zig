//! The devices of the account in the settings: which of them are verified or no longer used, and what
//! this device can do about each one. The workspace reads the list and carries out the actions.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const EncryptionSetup = @import("EncryptionSetup.zig");
const OwnDevices = @import("OwnDevices.zig");
const Devices = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

const inactive_ms = 90 * std.time.ms_per_day;
/// In characters.
const max_name = 100;

pub const Device = @import("../Workspace.zig").InspectedDevices.DeviceEntry;

pub const Filter = enum {
    all,
    verified,
    unverified,
    inactive,

    fn label(self: Filter) Text {
        return switch (self) {
            .all => i18n.mark("All"),
            .verified => i18n.mark("Verified"),
            .unverified => i18n.mark("Unverified"),
            .inactive => i18n.mark("Inactive"),
        };
    }

    /// Every device is verified or unverified, and a blocked one always unverified.
    fn shows(self: Filter, device: Device, now_ms: i64) bool {
        return switch (self) {
            .all => true,
            .verified => device.trust() == .verified,
            .unverified => device.trust() != .verified,
            .inactive => isInactive(device, now_ms),
        };
    }
};

/// Without a time from the server, nobody can say.
pub fn isInactive(device: Device, now_ms: i64) bool {
    return now_ms -| (device.last_seen_ts orelse return false) > inactive_ms;
}

pub const Env = struct {
    status: Inbox.Crypto.Status,
    is_preview: bool,
    is_offline: bool,
    /// Null until they are read.
    devices: ?[]const Device,
    device_id: Text,
    /// Null in the preview.
    setup: ?*const EncryptionSetup,
    now_ms: i64,
    management: OwnDevices.Management = .checking,
    /// This device and the server can sign in another one with a QR code.
    can_link: bool = false,
    /// Why the server did not list the devices the last time.
    failure: ?Inbox.Action.Failure.Kind = null,
};

pub const Action = union(enum) {
    none,
    refresh,
    retry_crypto,
    /// Asks the other devices of the account to verify this one.
    verify_this,
    verify: Text,
    set_blocked: struct { device_id: Text, blocked: bool },
    /// The request goes to `renaming`.
    rename: struct { device_id: Text, name: Text },
    /// Asks first. In the memory of the frame.
    remove: []const Text,
    /// Opens the page of the account, for this device or for all.
    open_page: ?Text,
    open_encryption,
    link,
    sign_out,
};

filter: Filter = .all,
/// The device whose details are open, by the hash of its ID.
expanded_id: ?u64 = null,
/// The chosen devices, by the hash of their ID.
selected: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// The device whose name is edited, by the hash of its ID.
renamed_id: ?u64 = null,
new_name: ui.TextBuffer = .{},
/// The request that stores `new_name`.
renaming: ?u64 = null,
rename_failure: ?Inbox.Action.Failure.Kind = null,
/// What became of a device that is no longer in the list.
notice: ?Text = null,

pub fn deinit(self: *Devices) void {
    self.selected.deinit(gpa);
    self.new_name.deinit();
    self.* = .{};
}

fn hashOf(device: Device) u64 {
    return std.hash.Wyhash.hash(0, device.device_id);
}

/// What is chosen must be in view, so another filter forgets it.
fn setFilter(self: *Devices, c: *ui.Context, filter: Filter) void {
    if (self.filter == filter) return;
    self.filter = filter;
    self.stopSelecting(c);
}

fn stopSelecting(self: *Devices, c: *ui.Context) void {
    self.selected.clearRetainingCapacity();
    c.changed = true;
}

fn stopRenaming(self: *Devices) void {
    self.renamed_id = null;
    self.renaming = null;
    self.rename_failure = null;
}

/// True if the action was the renaming that still shows.
pub fn complete(self: *Devices, action: *const Inbox.Action) bool {
    if (self.renaming == null or self.renaming != action.id) return false;
    self.renaming = null;
    const outcome = action.outcome.?;
    if (outcome != .failed) {
        self.stopRenaming();
    } else if (outcome.failed.kind == .not_found) {
        self.stopRenaming();
        self.notice = i18n.mark("This device no longer exists.");
    } else self.rename_failure = outcome.failed.kind;
    return true;
}

pub fn view(self: *Devices, c: *ui.Context, sys: design.System, env: Env) Action {
    var action: Action = .none;
    {
        const head = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
        defer head.end();
        _ = sys.anchor(c, "Your devices");
        ui.text(c, sys.t("Your devices"), .{ .size = sys.size(.title), .weight = .semibold });
        if (!env.is_preview and ui.button(c, sys.t("Refresh"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) action = .refresh;
    }
    // What the crypto store said before it was locked may no longer hold. The server needs no keys.
    const devices: ?[]const Device = if (env.devices) |list|
        if (env.status == .ready or (list.len > 0 and list[0].from_server)) list else null
    else
        null;
    if (whyUnavailable(env)) |reason| {
        const card = design.sectionCard(c, sys);
        defer card.end();
        say(c, sys, sys.tr(reason));
        if ((env.status == .locked or env.status == .failed) and ui.button(c, sys.t("Retry unlock"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked) action = .retry_crypto;
    }
    if (env.is_preview) return action;
    if (env.failure) |kind| if (!env.is_offline) {
        ui.key(c, "dev-failure");
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const words = ui.div(c).column().grow().minW(0);
        ui.text(c, sys.fmt(c, "The server did not list your devices: {s}.", .{sys.tr(kind.text())}), .{ .size = sys.size(.label), .color = sys.tokens.warning, .wrap = true });
        words.end();
        if (ui.button(c, sys.t("Retry"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) action = .refresh;
    };
    if (self.notice) |text| ui.text(c, sys.tr(text), .{ .size = sys.size(.label), .color = sys.tokens.warning, .wrap = true });

    var this: ?Device = null;
    var others: std.ArrayList(Device) = .empty;
    var unverified: usize = 0;
    var inactive: usize = 0;
    for (devices orelse &.{}) |device| {
        if (std.mem.eql(u8, device.device_id, env.device_id)) {
            this = device;
            continue;
        }
        others.append(c.alloc(), device) catch break;
        unverified += @intFromBool(device.trust() == .not_verified);
        inactive += @intFromBool(isInactive(device, env.now_ms));
    }
    if (unverified + inactive > 0) self.viewAdvice(c, sys, unverified, inactive);
    self.viewThis(c, sys, env, this, others.items.len > 0, &action);
    if (devices != null) self.viewOthers(c, sys, env, others.items, if (this) |device| device.trust() == .verified else false, &action);
    if (action != .none) self.notice = null;
    return action;
}

fn whyUnavailable(env: Env) ?Text {
    if (env.is_preview) return i18n.mark("Sign in to see your devices and verify them.");
    return switch (env.status) {
        .disabled => i18n.mark("This copy of Zatrix has no encryption, so it cannot tell which of your devices are verified."),
        .closed => i18n.mark("The encryption keys of this device are being opened."),
        .locked => i18n.mark("Your devices cannot be checked while the system keyring is locked. Unlock it and try again."),
        .failed => i18n.mark("Your devices cannot be checked, as the encryption keys of this device could not be opened. They are still on the disk, unchanged."),
        .ready => if (env.is_offline)
            i18n.mark("Offline. This is what this device knew last, and nothing can be verified until the connection is back.")
        else if (env.devices == null) i18n.mark("Reading your devices…") else null,
    };
}

fn viewAdvice(self: *Devices, c: *ui.Context, sys: design.System, unverified: usize, inactive: usize) void {
    const tc = design.toneColors(sys, .warning);
    ui.key(c, "dev-advice");
    const card = ui.div(c).column().wFull().p(14).gap(10).rounded(sys.radius).bg(tc.bg).border(tc.border).borderW(1);
    defer card.end();
    {
        const head = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer head.end();
        design.icon(c, .shield, 18, tc.fg);
        ui.text(c, sys.t("Security recommendations"), .{ .size = sys.size(.body), .weight = .semibold, .color = tc.fg });
    }
    if (unverified > 0) self.advise(c, sys, tc.fg, .unverified, if (unverified == 1)
        sys.t("1 other device is not verified. Verify it if it is yours.")
    else
        sys.fmt(c, "{d} other devices are not verified. Verify the ones that are yours.", .{unverified}));
    if (inactive > 0) self.advise(c, sys, tc.fg, .inactive, if (inactive == 1)
        sys.t("1 other device was not used for more than 90 days. Remove it if you no longer need it.")
    else
        sys.fmt(c, "{d} other devices were not used for more than 90 days. Remove the ones you no longer need.", .{inactive}));
}

fn advise(self: *Devices, c: *ui.Context, sys: design.System, color: ui.Color, filter: Filter, text: Text) void {
    ui.key(c, c.print("dev-advice:{t}", .{filter}));
    const row = ui.div(c).row().wFull().gap(12).itemsCenter();
    defer row.end();
    const words = ui.div(c).column().grow().minW(0);
    ui.text(c, text, .{ .size = sys.size(.label), .color = color, .wrap = true });
    words.end();
    if (ui.button(c, sys.t("Review"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked) {
        self.setFilter(c, filter);
        c.changed = true;
    }
}

fn viewThis(self: *Devices, c: *ui.Context, sys: design.System, env: Env, this: ?Device, has_others: bool, action: *Action) void {
    ui.key(c, "dev-this");
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, sys.t("This device"), .{ .size = sys.size(.message), .weight = .semibold });
    if (this) |device| {
        if (sys.wants("Device name")) self.expanded_id = hashOf(device);
        if (self.viewHead(c, sys, env, device, false)) {
            viewDetails(c, sys, env, device, if (device.ed25519 != null) sys.t("Your other devices show the same fingerprint for this one.") else sys.t("The encryption keys of this device are not known right now."));
            _ = sys.anchor(c, "Device name");
            if (self.renamed_id != hashOf(device)) {
                const row = ui.div(c).row().wFull();
                defer row.end();
                self.renameButton(c, sys, env, device);
            } else self.viewRename(c, sys, env, device, action);
        }
        if (env.status == .ready and device.trust() != .verified) viewVerifyThis(c, sys, env, has_others, action);
    } else {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const names = ui.div(c).column().grow().minW(0);
        ui.text(c, if (env.device_id.len > 0) design.clip(env.device_id) else sys.t("No device ID"), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        names.end();
        trustChip(c, sys, .unknown);
    }
    design.hLine(c, sys.tokens.outline_variant);
    const blocked = if (env.setup) |setup| setup.blocksSignOut() else false;
    if (blocked) say(c, sys, sys.t("Wait until the key backup is set up."));
    const row = ui.div(c).row().wFull();
    defer row.end();
    if (ui.button(c, sys.t("Sign out…"), .{ .variant = .danger, .size = sys.size(.label), .focusable = true, .disabled = blocked }).clicked) action.* = .sign_out;
}

fn viewVerifyThis(c: *ui.Context, sys: design.System, env: Env, has_others: bool, action: *Action) void {
    const is_new = if (env.setup) |setup| setup.step() == .set_up else false;
    say(c, sys, if (is_new)
        sys.t("Encryption is not set up for your account, so none of your devices can be verified yet.")
    else if (has_others)
        sys.t("Verify this device from another one that is verified, or with your recovery key. Until then it cannot verify your other devices.")
    else
        sys.t("Verify this device with your recovery key. You have no other device that could confirm it."));
    const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
    defer row.end();
    if (is_new) {
        if (ui.button(c, sys.t("Set up encryption…"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked) action.* = .open_encryption;
        return;
    }
    if (ui.button(c, sys.t("Verify this device"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !has_others or env.is_offline }).clicked) action.* = .verify_this;
    if (ui.button(c, sys.t("Use recovery key…"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) action.* = .open_encryption;
}

fn viewOthers(self: *Devices, c: *ui.Context, sys: design.System, env: Env, others: []const Device, can_verify: bool, action: *Action) void {
    ui.key(c, "dev-others");
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, sys.fmt(c, "Other devices ({d})", .{others.len}), .{ .size = sys.size(.message), .weight = .semibold });
    // Without the own ID, this device could be among them. Only the server knows which ones are left.
    const can_remove = env.management == .here and env.device_id.len > 0 and others.len > 0 and others[0].from_server;
    // A chosen device can be gone by now.
    var ids: std.ArrayList(Text) = .empty;
    if (can_remove) for (others) |device| if (self.filter.shows(device, env.now_ms) and self.selected.contains(hashOf(device))) {
        ids.append(c.alloc(), device.device_id) catch break;
    };
    const chosen = ids.items;
    if (others.len == 0) {
        say(c, sys, sys.t("You are signed in nowhere else."));
    } else {
        if (!can_remove) self.selected.clearRetainingCapacity();
        self.viewFilters(c, sys, env, chosen, action);
        var shown: usize = 0;
        for (others) |device| {
            if (!self.filter.shows(device, env.now_ms)) continue;
            shown += 1;
            ui.key(c, c.print("dev:{s}", .{device.device_id}));
            const box = ui.div(c).column().wFull().gap(8);
            defer box.end();
            design.hLine(c, sys.tokens.outline_variant);
            const is_open = self.viewHead(c, sys, env, device, can_remove);
            if (device.failed) ui.text(c, sys.t("That did not work. Try again."), .{ .size = sys.size(.caption), .color = sys.tokens.warning, .wrap = true });
            if (is_open) self.viewOther(c, sys, env, device, can_verify, can_remove, action);
        }
        if (shown == 0) say(c, sys, switch (self.filter) {
            .all, .verified => sys.t("None of them is verified."),
            .unverified => sys.t("All of them are verified."),
            .inactive => sys.t("None of them is known to be inactive."),
        });
    }
    if (env.can_link and chosen.len == 0) {
        const row = ui.div(c).row().wFull();
        defer row.end();
        _ = sys.anchor(c, "Link a new device…");
        if (ui.button(c, sys.t("Link a new device…"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true, .disabled = env.is_offline }).clicked) action.* = .link;
    }
    viewManagement(c, sys, env, others, can_remove and chosen.len == 0, action);
}

/// The filters, or what to do with the chosen devices.
fn viewFilters(self: *Devices, c: *ui.Context, sys: design.System, env: Env, chosen: []const Text, action: *Action) void {
    ui.key(c, "dev-filters");
    const row = ui.div(c).row().wFull().gap(6).itemsCenter().wrapRows(6);
    defer row.end();
    if (chosen.len == 0) {
        for (std.enums.values(Filter)) |filter| {
            if (design.listPill(c, sys, sys.tr(filter.label()), self.filter == filter)) self.setFilter(c, filter);
        }
        return;
    }
    ui.text(c, sys.fmt(c, "{d} selected", .{chosen.len}), .{ .size = sys.size(.label), .weight = .medium });
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) self.stopSelecting(c);
    if (ui.button(c, sys.t("Remove…"), .{ .variant = .danger, .size = sys.size(.caption), .focusable = true, .disabled = env.is_offline }).clicked) action.* = .{ .remove = chosen };
}

/// How to remove all of them, or why that is not possible here.
fn viewManagement(c: *ui.Context, sys: design.System, env: Env, others: []const Device, can_remove: bool, action: *Action) void {
    switch (env.management) {
        .checking => return,
        .here => if (!can_remove) return,
        else => {},
    }
    _ = sys.anchor(c, "Remove all other devices…");
    ui.key(c, "dev-management");
    const box = ui.div(c).column().wFull().gap(8);
    defer box.end();
    design.hLine(c, sys.tokens.outline_variant);
    switch (env.management) {
        .checking => unreachable,
        .failed => return say(c, sys, sys.t("It is not known yet how your server removes devices. Refresh to ask again.")),
        .elsewhere => return say(c, sys, sys.t("Your server removes devices on a page of its own, which it does not name. Look on the website of your homeserver.")),
        .browser => say(c, sys, sys.t("Your account has a page of its own, where you can remove devices. Refresh this list when you are done there.")),
        .here => {},
    }
    const row = ui.div(c).row().wFull();
    defer row.end();
    if (env.management == .browser) {
        if (ui.button(c, sys.t("Manage in browser"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) action.* = .{ .open_page = null };
    } else if (ui.button(c, sys.t("Remove all other devices…"), .{ .variant = .danger, .size = sys.size(.label), .focusable = true, .disabled = env.is_offline }).clicked) {
        const ids = c.alloc().alloc(Text, others.len) catch return;
        for (ids, others) |*id, device| id.* = device.device_id;
        action.* = .{ .remove = ids };
    }
}

fn viewOther(self: *Devices, c: *ui.Context, sys: design.System, env: Env, device: Device, can_verify: bool, can_remove: bool, action: *Action) void {
    const trust = device.trust();
    viewDetails(c, sys, env, device, switch (trust) {
        .verified => sys.t("Signed with your encryption identity, so it is yours."),
        .blocked => sys.t("This device sends it no new message keys. It can still read what it already received, and it stays signed in."),
        .no_encryption => sys.t("It has no encryption keys, so it can read no encrypted messages and cannot be verified. Remove it if you do not know it."),
        .unknown => sys.t("Its encryption keys are not known, so nothing says whether it is yours."),
        .not_verified => if (device.cross_signed_by_owner)
            sys.t("Your account signed it, but this device cannot check that until it is verified itself.")
        else
            sys.t("Nothing proves that it is yours. Verify it if you know it, or block it."),
    });
    if (trust == .not_verified and !can_verify) say(c, sys, sys.t("Verify this device first. Then it can verify the others."));
    // Only a device with keys gets any.
    const can_block = device.blocked or device.ed25519 != null;
    {
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer row.end();
        if (trust == .not_verified and can_verify and ui.button(c, sys.t("Verify"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = env.is_offline }).clicked) action.* = .{ .verify = device.device_id };
        if (can_block and ui.button(c, if (device.blocked) sys.t("Unblock") else sys.t("Block on this device"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) {
            action.* = .{ .set_blocked = .{ .device_id = device.device_id, .blocked = !device.blocked } };
        }
        if (can_remove and ui.button(c, sys.t("Remove…"), .{ .variant = .danger, .size = sys.size(.label), .focusable = true, .disabled = env.is_offline }).clicked) {
            const ids = c.alloc().alloc(Text, 1) catch return;
            ids[0] = device.device_id;
            action.* = .{ .remove = ids };
        }
        if (self.renamed_id != hashOf(device)) self.renameButton(c, sys, env, device);
        if (env.management == .browser and ui.button(c, sys.t("Remove in browser"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) action.* = .{ .open_page = device.device_id };
    }
    if (can_block and !device.blocked) say(c, sys, sys.t("Blocking counts only here: this device sends it no new message keys, your other devices still do, and it stays signed in."));
    if (self.renamed_id == hashOf(device)) self.viewRename(c, sys, env, device, action);
}

fn renameButton(self: *Devices, c: *ui.Context, sys: design.System, env: Env, device: Device) void {
    if (!ui.button(c, sys.t("Rename"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true, .disabled = env.is_offline }).clicked) return;
    self.stopRenaming();
    self.renamed_id = hashOf(device);
    self.new_name.set(device.display_name orelse "");
    self.new_name.focus();
    self.notice = null;
    c.changed = true;
}

/// The field for the new name, in place of the button.
fn viewRename(self: *Devices, c: *ui.Context, sys: design.System, env: Env, device: Device, action: *Action) void {
    ui.key(c, "dev-rename");
    const box = ui.div(c).column().wFull().gap(6);
    defer box.end();
    const entered = sys.field(c, &self.new_name, sys.t("Device name"), sys.t("Such as Work laptop"), false);
    const name = std.mem.trim(u8, self.new_name.text(), " \t\r\n");
    const length = std.unicode.utf8CountCodepoints(name) catch name.len;
    const is_running = self.renaming != null;
    const is_usable = length > 0 and length <= max_name and !is_running and !env.is_offline;
    if (length > max_name)
        ui.text(c, sys.fmt(c, "{d} characters are too many. At most {d} are allowed.", .{ length, max_name }), .{ .size = sys.size(.label), .color = sys.tokens.@"error", .wrap = true })
    else if (self.rename_failure) |kind|
        ui.text(c, sys.fmt(c, "The name was not saved: {s}.", .{sys.tr(kind.text())}), .{ .size = sys.size(.label), .color = sys.tokens.@"error", .wrap = true });
    say(c, sys, sys.t("People you talk to can see this name."));
    const row = ui.div(c).row().wFull().gap(6);
    defer row.end();
    const saved = ui.button(c, if (is_running) sys.t("Saving…") else sys.t("Save"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !is_usable }).clicked;
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
        self.stopRenaming();
        c.changed = true;
    } else if ((saved or entered) and is_usable) {
        self.rename_failure = null;
        action.* = .{ .rename = .{ .device_id = device.device_id, .name = name } };
    }
}

/// The name of a device, when it was last used and how far it is trusted. A click opens and closes its
/// details, and the box beside it chooses it. True while they are open.
fn viewHead(self: *Devices, c: *ui.Context, sys: design.System, env: Env, device: Device, has_box: bool) bool {
    const id = hashOf(device);
    const was_open = self.expanded_id == id;
    const toggle: Text = if (was_open) sys.t("Hide details") else sys.t("Details");
    const clock = sys.chat.clock;
    const activity: ?Text = if (device.last_seen_ts) |ts|
        if (isInactive(device, env.now_ms)) sys.t("Inactive for 90+ days") else sys.fmt(c, "Last active {s}", .{sys.dateText(c, clock.day(past(ts, env.now_ms)))})
    else
        null;
    ui.key(c, "dev-line");
    const line = ui.div(c).row().wFull().gap(2).itemsCenter();
    defer line.end();
    if (has_box) {
        const is_chosen = self.selected.contains(id);
        ui.key(c, "dev-box");
        const box = ui.div(c).size(30, 30).center().rounded(sys.radius).hover(sys.tokens.surface_high).control();
        defer box.end();
        c.addA11y(box.index, .checkbox, sys.fmt(c, "Select {s}", .{design.clip(device.name())}), "", is_chosen, true);
        design.checkMark(c, sys, is_chosen);
        if (c.interact(box.index, .{ .focusable = true }).clicked) {
            if (!self.selected.remove(id)) self.selected.put(gpa, id, {}) catch {};
            c.changed = true;
        }
    }
    ui.key(c, "dev-head");
    const row = ui.div(c).row().grow().minW(0).px(6).py(6).gap(8).itemsCenter().rounded(sys.radius).hover(sys.tokens.surface_high).control();
    const label = c.print("{s}, {s}, {s}{s}", .{ design.clip(device.name()), sys.tr(device.trust().label()), if (activity) |text| c.print("{s}, ", .{text}) else "", toggle });
    ui.access.describe(c, row.index, .{ .role = .button, .label = label });
    const hit = c.interact(row.index, .{ .focusable = true });
    {
        const names = ui.div(c).column().grow().minW(0).gap(2);
        defer names.end();
        ui.text(c, design.clip(device.name()), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        const second: Text = if (activity) |text| c.print("{s} · {s}", .{ text, toggle }) else toggle;
        if (second.len > 0) ui.text(c, second, .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    }
    trustChip(c, sys, device.trust());
    row.end();
    if (hit.clicked) {
        self.expanded_id = if (was_open) null else id;
        c.changed = true;
    }
    return self.expanded_id == id;
}

/// A server whose clock is ahead must not name a day that is still to come.
fn past(ts: i64, now_ms: i64) u64 {
    return @intCast(@max(0, @min(ts, now_ms)));
}

fn viewDetails(c: *ui.Context, sys: design.System, env: Env, device: Device, explanation: Text) void {
    ui.key(c, "dev-details");
    const box = ui.div(c).column().wFull().p(10).gap(8).rounded(sys.radius).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1);
    defer box.end();
    fact(c, sys, sys.t("Device ID"), design.clip(device.device_id));
    fact(c, sys, sys.t("Fingerprint (Ed25519)"), if (device.ed25519) |key| fingerprint(c.alloc(), key) else sys.t("Not known"));
    if (device.last_seen_ts) |ts| {
        const clock = sys.chat.clock;
        const ms = past(ts, env.now_ms);
        fact(c, sys, sys.t("Last activity"), c.print("{s} {s}", .{ sys.dateText(c, clock.day(ms)), clock.at(c, ms) }));
    }
    if (device.last_seen_ip) |ip| if (ip.len > 0) fact(c, sys, sys.t("IP address"), design.clip(ip));
    say(c, sys, explanation);
}

fn fact(c: *ui.Context, sys: design.System, label: Text, value: Text) void {
    const box = ui.div(c).column().wFull().gap(2);
    defer box.end();
    c.node(box.index).style.selectable = true;
    ui.text(c, label, .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant });
    ui.text(c, value, .{ .size = sys.size(.label), .mono = true, .wrap = true });
}

/// In groups of four, which are easier to compare.
pub fn fingerprint(a: std.mem.Allocator, key: Text) Text {
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(a, key.len + key.len / 4) catch return key;
    for (key, 0..) |char, index| {
        if (index > 0 and index % 4 == 0) out.appendAssumeCapacity(' ');
        out.appendAssumeCapacity(char);
    }
    return out.items;
}

pub fn trustChip(c: *ui.Context, sys: design.System, trust: Device.Trust) void {
    design.statusChip(c, sys, sys.tr(trust.label()), switch (trust) {
        .verified => .success,
        .not_verified, .no_encryption => .warning,
        .blocked => .danger,
        .unknown => .neutral,
    });
}

fn say(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}
