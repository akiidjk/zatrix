//! The devices of the account in the settings: which of them are verified, and what this device can
//! do about each one. The workspace reads the list and carries out the actions.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const EncryptionSetup = @import("EncryptionSetup.zig");
const Devices = @This();
const Text = []const u8;

pub const Device = @import("../Workspace.zig").InspectedDevices.DeviceEntry;

pub const Filter = enum {
    all,
    verified,
    unverified,

    fn label(self: Filter) Text {
        return switch (self) {
            .all => "All",
            .verified => "Verified",
            .unverified => "Unverified",
        };
    }

    /// Every device is in one of the last two, a blocked one always in the unverified ones.
    fn shows(self: Filter, device: Device) bool {
        return switch (self) {
            .all => true,
            .verified => device.trust() == .verified,
            .unverified => device.trust() != .verified,
        };
    }
};

pub const Env = struct {
    status: Inbox.Crypto.Status,
    is_preview: bool,
    is_offline: bool,
    /// Null until they are read.
    devices: ?[]const Device,
    device_id: Text,
    /// Null in the preview.
    setup: ?*const EncryptionSetup,
};

pub const Action = union(enum) {
    none,
    refresh,
    retry_crypto,
    /// Asks the other devices of the account to verify this one.
    verify_this,
    verify: Text,
    set_blocked: struct { device_id: Text, blocked: bool },
    open_encryption,
    sign_out,
};

filter: Filter = .all,
/// The device whose details are open, by the hash of its ID.
expanded_id: ?u64 = null,

pub fn view(self: *Devices, c: *ui.Context, sys: design.System, env: Env) Action {
    var action: Action = .none;
    {
        const head = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8);
        defer head.end();
        ui.text(c, "Your devices", .{ .size = sys.scaleFont(16), .weight = .semibold });
        if (env.status == .ready and ui.button(c, "Refresh", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) action = .refresh;
    }
    const devices: []const Device = if (env.status == .ready) env.devices orelse &.{} else &.{};
    if (whyUnavailable(env)) |reason| {
        const card = design.sectionCard(c, sys);
        defer card.end();
        say(c, sys, reason);
        if ((env.status == .locked or env.status == .failed) and ui.button(c, "Retry unlock", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) action = .retry_crypto;
    }
    if (env.is_preview) return action;

    var this: ?Device = null;
    var others: usize = 0;
    var unverified: usize = 0;
    for (devices) |device| {
        if (std.mem.eql(u8, device.device_id, env.device_id)) {
            this = device;
            continue;
        }
        others += 1;
        unverified += @intFromBool(device.trust() == .not_verified);
    }
    if (unverified > 0) self.viewAdvice(c, sys, unverified);
    self.viewThis(c, sys, env, this, others > 0, &action);
    if (env.status == .ready and env.devices != null) self.viewOthers(c, sys, env, devices, .{
        .count = others,
        .can_verify = if (this) |device| device.trust() == .verified else false,
    }, &action);
    return action;
}

fn whyUnavailable(env: Env) ?Text {
    if (env.is_preview) return "Sign in to see your devices and verify them.";
    return switch (env.status) {
        .disabled => "This build has no encryption, so it cannot tell which of your devices are verified. Build with -Dcrypto=true to list them.",
        .closed => "The encryption keys of this device are being opened.",
        .locked => "Your devices cannot be checked while the system keyring is locked. Unlock it and try again.",
        .failed => "Your devices cannot be checked, as the encryption keys of this device could not be opened. They are still on the disk, unchanged.",
        .ready => if (env.is_offline)
            "Offline. This is what this device knew last, and nothing can be verified until the connection is back."
        else if (env.devices == null) "Reading your devices…" else null,
    };
}

fn viewAdvice(self: *Devices, c: *ui.Context, sys: design.System, count: usize) void {
    const tc = design.toneColors(sys, .warning);
    ui.key(c, "dev-advice");
    const card = ui.div(c).row().wFull().p(14).gap(12).itemsCenter().rounded(sys.radius).bg(tc.bg).border(tc.border).borderW(1);
    defer card.end();
    design.icon(c, .shield, 18, tc.fg);
    {
        const words = ui.div(c).column().grow().minW(0).gap(2);
        defer words.end();
        ui.text(c, "Security recommendations", .{ .size = 13, .weight = .semibold, .color = tc.fg });
        ui.text(c, if (count == 1)
            "1 other device is not verified. Verify it if it is yours."
        else
            c.print("{d} other devices are not verified. Verify the ones that are yours.", .{count}), .{ .size = 12, .color = tc.fg, .wrap = true });
    }
    if (ui.button(c, "Review", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
        self.filter = .unverified;
        c.changed = true;
    }
}

fn viewThis(self: *Devices, c: *ui.Context, sys: design.System, env: Env, this: ?Device, has_others: bool, action: *Action) void {
    ui.key(c, "dev-this");
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, "This device", .{ .size = sys.scaleFont(14), .weight = .semibold });
    if (this) |device| {
        if (self.viewHead(c, sys, device)) viewDetails(c, sys, device, "Your other devices show the same fingerprint for this one.");
        if (device.trust() != .verified) viewVerifyThis(c, sys, env, has_others, action);
    } else {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const names = ui.div(c).column().grow().minW(0);
        ui.text(c, if (env.device_id.len > 0) design.clip(env.device_id) else "No device ID", .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        names.end();
        trustChip(c, sys, .unknown);
    }
    design.hLine(c, sys.tokens.outline_variant);
    const blocked = if (env.setup) |setup| setup.blocksSignOut() else false;
    if (blocked) say(c, sys, "Wait until the key backup is set up.");
    const row = ui.div(c).row().wFull();
    defer row.end();
    if (ui.button(c, "Sign out…", .{ .variant = .danger, .size = 12, .focusable = true, .disabled = blocked }).clicked) action.* = .sign_out;
}

fn viewVerifyThis(c: *ui.Context, sys: design.System, env: Env, has_others: bool, action: *Action) void {
    const is_new = if (env.setup) |setup| setup.step() == .set_up else false;
    say(c, sys, if (is_new)
        "Encryption is not set up for your account, so none of your devices can be verified yet."
    else if (has_others)
        "Verify this device from another one that is verified, or with your recovery key. Until then it cannot verify your other devices."
    else
        "Verify this device with your recovery key. You have no other device that could confirm it.");
    const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
    defer row.end();
    if (is_new) {
        if (ui.button(c, "Set up encryption…", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) action.* = .open_encryption;
        return;
    }
    if (ui.button(c, "Verify this device", .{ .variant = .primary, .size = 12, .focusable = true, .disabled = !has_others or env.is_offline }).clicked) action.* = .verify_this;
    if (ui.button(c, "Use recovery key…", .{ .variant = .secondary, .size = 12, .focusable = true }).clicked) action.* = .open_encryption;
}

fn viewOthers(self: *Devices, c: *ui.Context, sys: design.System, env: Env, devices: []const Device, others: struct { count: usize, can_verify: bool }, action: *Action) void {
    ui.key(c, "dev-others");
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, c.print("Other devices ({d})", .{others.count}), .{ .size = sys.scaleFont(14), .weight = .semibold });
    if (others.count == 0) return say(c, sys, "You are signed in nowhere else.");
    {
        const pills = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer pills.end();
        for (std.enums.values(Filter)) |filter| {
            if (design.filterPill(c, c.print("dev-filter:{t}", .{filter}), filter.label(), self.filter == filter, sys)) self.filter = filter;
        }
    }
    var shown: usize = 0;
    for (devices) |device| {
        if (std.mem.eql(u8, device.device_id, env.device_id) or !self.filter.shows(device)) continue;
        shown += 1;
        ui.key(c, c.print("dev:{s}", .{device.device_id}));
        const box = ui.div(c).column().wFull().gap(8);
        defer box.end();
        design.hLine(c, sys.tokens.outline_variant);
        const is_open = self.viewHead(c, sys, device);
        if (device.failed) ui.text(c, "That did not work. Try again.", .{ .size = 11, .color = sys.tokens.warning, .wrap = true });
        if (is_open) viewOther(c, sys, env, device, others.can_verify, action);
    }
    if (shown == 0) say(c, sys, if (self.filter == .verified) "None of them is verified." else "All of them are verified.");
}

fn viewOther(c: *ui.Context, sys: design.System, env: Env, device: Device, can_verify: bool, action: *Action) void {
    const trust = device.trust();
    viewDetails(c, sys, device, switch (trust) {
        .verified => "Signed with your encryption identity, so it is yours.",
        .blocked => "This device sends it no new message keys. It can still read what it already received, and it stays signed in.",
        .unknown => "Its encryption keys are not known, so nothing says whether it is yours.",
        .not_verified => if (device.cross_signed_by_owner)
            "Your account signed it, but this device cannot check that until it is verified itself."
        else
            "Nothing proves that it is yours. Verify it if you know it, or block it.",
    });
    if (trust == .not_verified and !can_verify) say(c, sys, "Verify this device first. Then it can verify the others.");
    {
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer row.end();
        if (trust == .not_verified and can_verify and ui.button(c, "Verify", .{ .variant = .primary, .size = 12, .focusable = true, .disabled = env.is_offline }).clicked) action.* = .{ .verify = device.device_id };
        if (ui.button(c, if (device.blocked) "Unblock" else "Block on this device", .{ .variant = .secondary, .size = 12, .focusable = true }).clicked) {
            action.* = .{ .set_blocked = .{ .device_id = device.device_id, .blocked = !device.blocked } };
        }
    }
    if (!device.blocked) say(c, sys, "Blocking counts only here: this device sends it no new message keys, your other devices still do, and it stays signed in.");
}

/// The name of a device and how far it is trusted. A click opens and closes its details. True while they are open.
fn viewHead(self: *Devices, c: *ui.Context, sys: design.System, device: Device) bool {
    const id = std.hash.Wyhash.hash(0, device.device_id);
    const was_open = self.expanded_id == id;
    const toggle: Text = if (was_open) "Hide details" else "Details";
    ui.key(c, "dev-head");
    const row = ui.div(c).row().wFull().px(6).py(6).gap(8).itemsCenter().rounded(sys.radius).hover(sys.tokens.surface_high).control();
    ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}, {s}, {s}", .{ design.clip(device.name()), device.trust().label(), toggle }) });
    const hit = c.interact(row.index, .{ .focusable = true });
    {
        const names = ui.div(c).column().grow().minW(0).gap(2);
        defer names.end();
        ui.text(c, design.clip(device.name()), .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        ui.text(c, toggle, .{ .size = 11, .color = sys.tokens.on_surface_variant });
    }
    trustChip(c, sys, device.trust());
    row.end();
    if (hit.clicked) {
        self.expanded_id = if (was_open) null else id;
        c.changed = true;
    }
    return self.expanded_id == id;
}

fn viewDetails(c: *ui.Context, sys: design.System, device: Device, explanation: Text) void {
    ui.key(c, "dev-details");
    const box = ui.div(c).column().wFull().p(10).gap(8).rounded(sys.radius).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1);
    defer box.end();
    fact(c, sys, "Device ID", design.clip(device.device_id));
    fact(c, sys, "Fingerprint (Ed25519)", if (device.ed25519) |key| fingerprint(c.alloc(), key) else "Not known");
    say(c, sys, explanation);
}

fn fact(c: *ui.Context, sys: design.System, label: Text, value: Text) void {
    const box = ui.div(c).column().wFull().gap(2);
    defer box.end();
    c.node(box.index).style.selectable = true;
    ui.text(c, label, .{ .size = 11, .color = sys.tokens.on_surface_variant });
    ui.text(c, value, .{ .size = 12, .mono = true, .wrap = true });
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
    design.statusChip(c, sys, trust.label(), switch (trust) {
        .verified => .success,
        .not_verified => .warning,
        .blocked => .danger,
        .unknown => .neutral,
    });
}

fn say(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true });
}
