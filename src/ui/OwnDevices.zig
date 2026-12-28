//! The devices of the user, for everything that shows or weighs them. The server says which there are,
//! and the crypto store what is known about their keys. Either can be missing. It submits its own
//! worker actions and keeps their outcomes.
const std = @import("std");
const matrix = @import("matrix");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const InspectedDevices = @import("../Workspace.zig").InspectedDevices;
const Device = InspectedDevices.DeviceEntry;
const OwnDevices = @This();
const Text = []const u8;

/// Where devices are removed.
pub const Management = enum {
    /// The server did not say yet.
    checking,
    /// It could not be asked.
    failed,
    here,
    /// On the page of the account.
    browser,
    /// On a page of the account that the server does not name.
    elsewhere,
};

list: ?InspectedDevices = null,
/// `keys` or `listed` changed since `list` was made of them.
is_stale: bool = false,
/// The last answer of the crypto store. Null while the store is not open.
keys: ?Inbox.Action = null,
keys_id: ?u64 = null,
/// The sync after which they were last read, while something shows them.
keys_at: ?u64 = null,
/// Tells whether devices came or went in the store.
keys_hash: u64 = 0,
/// The last list of the server. It stays when a later request fails.
listed: ?Inbox.Action = null,
listed_id: ?u64 = null,
/// The server is asked for its list once it can be. Syncs do not set this.
wanted: bool = false,
failure: ?Inbox.Action.Failure.Kind = null,
is_page_open: bool = false,
is_account_open: bool = false,
/// How the account is managed, which is asked once in a session.
account: ?Inbox.Action = null,
account_id: ?u64 = null,
account_failed: bool = false,
/// The server is asked that once it can be.
wants_account: bool = false,

pub fn deinit(self: *OwnDevices) void {
    if (self.list) |*list| list.deinit();
    for ([_]*?Inbox.Action{ &self.keys, &self.listed, &self.account }) |kept| replace(kept, null);
    self.* = .{};
}

fn replace(kept: *?Inbox.Action, next: ?Inbox.Action) void {
    if (kept.*) |*old| old.deinit();
    kept.* = next;
}

/// Called in every frame. `is_shown` is about the devices anywhere, `is_page_open` about their page, and
/// `is_account_open` about the page of the account.
pub fn poll(self: *OwnDevices, worker: *Inbox.Worker, user_id: Text, is_shown: bool, is_page_open: bool, is_account_open: bool) void {
    const is_ready = worker.crypto.getStatus() == .ready;
    if (!is_ready and self.keys != null) {
        replace(&self.keys, null);
        self.is_stale = true;
    }
    if (!is_shown) {
        self.keys_at = null;
    } else if (is_ready and self.keys_id == null and self.keys_at != worker.syncs) {
        self.keys_at = worker.syncs;
        self.keys_id = worker.submit(.{ .user_devices = .{ .user_id = user_id } });
    }
    if (is_page_open and !self.is_page_open) self.wanted = true;
    self.is_page_open = is_page_open;
    if (is_account_open and !self.is_account_open) self.wants_account = true;
    self.is_account_open = is_account_open;
    if (is_page_open and self.wanted and self.listed_id == null and worker.ready and !worker.offline) {
        self.wanted = false;
        self.listed_id = worker.submit(.list_server_devices);
        self.failure = if (self.listed_id == null) .storage else null;
        self.wants_account = true;
    }
    if (self.wants_account and (is_page_open or is_account_open) and self.account == null and self.account_id == null and worker.ready and !worker.offline) {
        self.wants_account = false;
        self.account_failed = false;
        self.account_id = worker.submit(.find_account);
    }
    if (self.is_stale) self.merge(user_id);
}

fn merge(self: *OwnDevices, user_id: Text) void {
    const keys = if (self.keys) |action| action.outcome.?.devices else null;
    const next: ?InspectedDevices = if (self.listed) |action|
        InspectedDevices.merge(user_id, action.outcome.?.server_devices, keys) catch return
    else if (keys) |found|
        InspectedDevices.init(user_id, found) catch return
    else
        null;
    if (self.list) |*old| old.deinit();
    self.list = next;
    self.is_stale = false;
}

pub const Completion = union(enum) {
    /// The action is not from here, and stays with the caller.
    other,
    done,
    /// The crypto store could not be read, which shows nowhere else.
    failed: Inbox.Action.Failure.Kind,
};

/// Takes the action, unless the result is `.other`.
pub fn complete(self: *OwnDevices, action: *Inbox.Action) Completion {
    const outcome = action.outcome.?;
    if (self.keys_id == action.id) {
        self.keys_id = null;
        if (outcome != .devices) {
            defer action.deinit();
            return if (outcome == .failed) .{ .failed = outcome.failed.kind } else .done;
        }
        var hash: u64 = 0;
        for (outcome.devices) |device| if (!device.is_deleted) {
            hash +%= std.hash.Wyhash.hash(0, device.device_id);
        };
        // A device came or went since the server listed them.
        if (self.keys != null and self.keys_hash != hash) self.wanted = true;
        self.keys_hash = hash;
        replace(&self.keys, action.*);
        self.is_stale = true;
        return .done;
    }
    if (self.listed_id == action.id) {
        self.listed_id = null;
        if (outcome == .server_devices) {
            replace(&self.listed, action.*);
            self.is_stale = true;
            return .done;
        }
        defer action.deinit();
        self.failure = if (outcome == .failed) outcome.failed.kind else .internal;
        // Asked again once the connection is back.
        if (self.failure == .offline) self.wanted = true;
        return .done;
    }
    if (self.account_id == action.id) {
        self.account_id = null;
        if (outcome == .account) {
            replace(&self.account, action.*);
            return .done;
        }
        defer action.deinit();
        self.account_failed = true;
        if (outcome == .failed and outcome.failed.kind == .offline) self.wants_account = true;
        return .done;
    }
    return .other;
}

pub fn devices(self: *const OwnDevices) ?[]const Device {
    return if (self.list) |list| list.devices else null;
}

/// Null while nobody can say which of them are verified.
pub fn checked(self: *const OwnDevices) ?[]const Device {
    return if (self.keys != null) self.devices() else null;
}

pub fn management(self: *const OwnDevices) Management {
    const action = self.account orelse return if (self.account_failed) .failed else .checking;
    return switch (action.outcome.?.account) {
        .legacy => .here,
        .oauth_unusable => .elsewhere,
        .oauth => |metadata| if (metadata.account_management_uri != null) .browser else .elsewhere,
    };
}

/// Whether the server lets one device sign in another one.
pub fn canLink(self: *const OwnDevices) bool {
    const action = self.account orelse return false;
    const account = action.outcome.?.account;
    return account == .oauth and account.oauth.supportsDeviceAuthorization();
}

/// The page on which the user removes the device, or manages all of them. If the server does not offer
/// that one, the start page of the account. In the memory of `a`.
pub fn pageUrl(self: *const OwnDevices, a: std.mem.Allocator, device_id: ?Text) ?Text {
    return self.accountUrl(a, if (device_id != null) "org.matrix.device_delete" else "org.matrix.devices_list", device_id);
}

/// The page for an action of the account. Its start page for null, or if the server does not offer that one.
pub fn accountUrl(self: *const OwnDevices, a: std.mem.Allocator, action_name: ?Text, device_id: ?Text) ?Text {
    const action = self.account orelse return null;
    if (action.outcome.?.account != .oauth) return null;
    const metadata = action.outcome.?.account.oauth;
    return matrix.oauth.accountManagementUrlAlloc(a, metadata, .{
        .action = action_name orelse return metadata.account_management_uri,
        .device_id = device_id,
        .scheme_policy = session_mod.scheme_policy,
    }) catch metadata.account_management_uri;
}
