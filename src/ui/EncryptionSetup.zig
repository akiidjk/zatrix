//! Encryption setup inside the E2EE card of the settings: the one next step that fits the account,
//! and the room key file. It submits its own worker actions and consumes their outcomes.
//!
//! Nothing is offered until the server was asked for the identity of the account, so an unloaded
//! state is never taken for an account without one. A new recovery key lives only here: the
//! workspace keeps this panel open until the user says that they saved it.
const std = @import("std");
const i18n = @import("../i18n.zig");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const EncryptionSetup = @This();
const Action = Inbox.Action;
const OwnedSecrets = @import("../client/QrLogin.zig").OwnedSecrets;
const Text = []const u8;

const gpa = std.heap.c_allocator;
const zeroing = session_mod.zeroing_gpa;
pub const min_passphrase = 8;

pub const Step = enum { checking, set_up, not_held, no_backup, no_recovery_key, ready };

/// What `complete` did with a finished action.
pub const Effect = enum { ignored, consumed, keys_imported };

const Op = enum { check, bootstrap, enable_backup, back_up, turn_off, recover, verify, save_key, export_keys, import_keys };
const Backup = struct { on: bool, recoverable: bool, server: bool, replaced: bool, total: usize, backed_up: usize };

/// Load the state again at the next chance.
stale: bool = true,
/// The queries of the current load.
identity_id: ?u64 = null,
keys_id: ?u64 = null,
backup_id: ?u64 = null,
has_identity: ?bool = null,
/// This device holds all private cross-signing keys.
holds_identity: ?bool = null,
/// See `receive`.
received: ?OwnedSecrets = null,
backup: ?Backup = null,
/// The last question about the backup was answered.
is_backup_known: bool = false,
done_flows: usize = 0,
/// After a verification, the other device sends the identity with a later sync: ask again after this
/// one, for as many syncs.
expected: struct { sync: u64 = 0, tries: u8 = 0 } = .{},

/// The request of the user that runs. Buttons are disabled meanwhile.
running: ?struct { id: u64, op: Op } = null,
failure: ?struct { op: Op, kind: Action.Failure.Kind } = null,
note: ?Text = null,
note_buf: [128]u8 = undefined,
/// Of the last frame, for the texts that are kept.
locale: i18n.Locale = .en,

asks_password: bool = false,
wrong_password: bool = false,
unsupported_uia: bool = false,
/// What `enable_backup` found on the server.
found: enum { none, secret_storage, backup } = .none,
confirm: enum { none, reset, replace, turn_off } = .none,
/// The running or failed request replaces the identity or the backup.
reset: bool = false,
replace: bool = false,

/// Allocated with `zeroing`. Shown once and stored nowhere else.
new_key: ?[]u8 = null,

password: ui.TextBuffer = .{},
recovery_key: ui.TextBuffer = .{},
passphrase: ui.TextBuffer = .{},
passphrase_again: ui.TextBuffer = .{},
import_passphrase: ui.TextBuffer = .{},
file_form: enum { none, exporting, importing } = .none,
banner_dismissed: bool = false,
/// The settings tab with this panel was drawn last frame.
visible: bool = false,
/// Takes the place of the native file dialogs, which headless tests cannot open.
dialog_path: ?Text = null,

pub fn buffers(self: *EncryptionSetup) [5]*ui.TextBuffer {
    return .{ &self.password, &self.recovery_key, &self.passphrase, &self.passphrase_again, &self.import_passphrase };
}

fn wipe(buffer: *ui.TextBuffer) void {
    std.crypto.secureZero(u8, buffer.buf.allocatedSlice());
    buffer.clear();
}

pub fn deinit(self: *EncryptionSetup) void {
    for (self.buffers()) |buffer| {
        wipe(buffer);
        buffer.deinit();
    }
    self.forgetKey();
    if (self.received) |*secrets| secrets.deinit();
    self.received = null;
}

fn forgetKey(self: *EncryptionSetup) void {
    // The zeroing allocator wipes what it frees.
    if (self.new_key) |key| zeroing.free(key);
    self.new_key = null;
}

/// The panel is gone: wipes what was typed and closes what was open. The new recovery key stays.
pub fn leave(self: *EncryptionSetup, c: ?*ui.Context) void {
    self.visible = false;
    self.confirm = .none;
    self.file_form = .none;
    self.asks_password = false;
    self.unsupported_uia = false;
    self.note = null;
    for (self.buffers()) |buffer| {
        wipe(buffer);
        const ctx = c orelse continue;
        if (ctx.edits.fetchRemove(buffer.last_id)) |entry| {
            var undo = entry.value.undo;
            undo.deinit(ctx.gpa);
        }
    }
}

pub fn holdsKey(self: *const EncryptionSetup) bool {
    return self.new_key != null;
}

/// Signing out now would lose a recovery key that is shown or on its way.
pub fn blocksSignOut(self: *const EncryptionSetup) bool {
    return self.holdsKey() or if (self.running) |running| running.op == .enable_backup else false;
}

pub fn step(self: *const EncryptionSetup) Step {
    if (!(self.has_identity orelse return .checking)) return .set_up;
    if (!(self.holds_identity orelse return .checking)) return .not_held;
    const backup = self.backup orelse return .checking;
    if (!backup.on) return .no_backup;
    return if (backup.recoverable) .ready else .no_recovery_key;
}

/// What the server says of the key backup, for a decision that needs more than the last known state.
pub fn backupState(self: *const EncryptionSetup) union(enum) { checking, failed, known: Backup } {
    if (self.stale or self.backup_id != null) return .checking;
    return if (self.is_backup_known) .{ .known = self.backup.? } else .failed;
}

pub fn backUp(self: *EncryptionSetup, worker: *Inbox.Worker) void {
    if (self.running == null) self.submit(worker, .back_up, .back_up_room_keys);
}

/// Takes over the keys that came with a sign-in by QR code, and gives them to the store once that is open.
pub fn receive(self: *EncryptionSetup, secrets: OwnedSecrets) void {
    if (self.received) |*old| old.deinit();
    self.received = secrets;
}

/// Asks for the state of the account once the worker can reach the server.
pub fn poll(self: *EncryptionSetup, worker: *Inbox.Worker, user_id: Text) void {
    var done: usize = 0;
    for (worker.verifications.items) |flow| done += @intFromBool(flow.phase == .done);
    if (done != self.done_flows) {
        self.done_flows = done;
        self.stale = true;
        self.expected = .{ .sync = worker.syncs, .tries = 20 };
    }
    if (self.holds_identity orelse false) self.expected.tries = 0;
    if (self.expected.tries > 0 and self.expected.sync != worker.syncs) {
        self.expected = .{ .sync = worker.syncs, .tries = self.expected.tries - 1 };
        self.stale = true;
    }
    if (self.received) |*secrets| if (self.running == null and !worker.offline and worker.ready and worker.crypto.getStatus() == .ready) {
        self.submit(worker, .recover, .{ .import_secrets = secrets.value });
        secrets.deinit();
        self.received = null;
    };
    if (!self.stale or worker.offline or !worker.ready or worker.crypto.getStatus() != .ready) return;
    self.stale = false;
    if (self.failure) |failure| {
        if (failure.op == .check) self.failure = null;
    }
    // In this order, so that the key status is read after the server query.
    self.identity_id = worker.submit(.{ .user_identity = .{ .user_id = user_id, .fetch = true } });
    self.keys_id = worker.submit(.cross_signing_status);
    self.backup_id = worker.submit(.backup_status);
}

pub fn complete(self: *EncryptionSetup, action: *const Action) Effect {
    const outcome = action.outcome orelse return .ignored;
    if (self.identity_id == action.id) {
        self.identity_id = null;
        switch (outcome) {
            .identity => |identity| self.has_identity = identity != null,
            else => self.checkFailed(outcome),
        }
    } else if (self.keys_id == action.id) {
        self.keys_id = null;
        switch (outcome) {
            .cross_signing => |status| self.holds_identity = status.is_complete,
            else => self.checkFailed(outcome),
        }
    } else if (self.backup_id == action.id) {
        self.backup_id = null;
        self.is_backup_known = outcome == .backup;
        switch (outcome) {
            .backup => |b| self.backup = .{
                .on = b.version != null,
                .recoverable = b.recoverable,
                .server = b.server_version != null,
                .replaced = b.replaced,
                .total = b.total,
                .backed_up = b.backed_up,
            },
            else => self.checkFailed(outcome),
        }
    } else {
        const running = self.running orelse return .ignored;
        if (running.id != action.id) return .ignored;
        self.running = null;
        return self.finish(running.op, outcome);
    }
    return .consumed;
}

fn checkFailed(self: *EncryptionSetup, outcome: Action.Outcome) void {
    // What the user asked for stays reported.
    if (self.failure) |failure| if (failure.op != .check) return;
    if (outcome == .failed) self.failure = .{ .op = .check, .kind = outcome.failed.kind };
}

fn finish(self: *EncryptionSetup, op: Op, outcome: Action.Outcome) Effect {
    self.failure = null;
    switch (outcome) {
        .failed => |failure| {
            self.failure = .{ .op = op, .kind = failure.kind };
            // Another device made an identity since it was asked for.
            if (failure.kind == .invalid_state) self.stale = true;
            return .consumed;
        },
        .password_required => |required| {
            self.asks_password = true;
            self.wrong_password = required.wrong_password;
            return .consumed;
        },
        .unsupported_uia => {
            self.unsupported_uia = true;
            return .consumed;
        },
        .backup_enabled => |enabled| {
            self.found = .none;
            if (enabled.recovery_key) |key| {
                self.forgetKey();
                self.new_key = zeroing.dupe(u8, key) catch null;
                if (self.new_key == null) self.failure = .{ .op = op, .kind = .internal };
            }
        },
        .secret_storage_exists => self.found = .secret_storage,
        .backup_exists => self.found = .backup,
        .no_secret_storage => self.note = i18n.mark("The server has nothing that this recovery key could open."),
        .no_backup => self.note = i18n.mark("No key backup is on."),
        .verification => self.note = i18n.mark("Verification request sent. Accept it on your other device."),
        .recovered => |recovered| {
            self.note = self.locale.bufPrint(&self.note_buf, "Recovered {d}/{d} room keys.", .{ recovered.keys.imported, recovered.keys.total }) catch null;
            if (recovered.backup == .mismatched or recovered.cross_signing == .mismatched) self.note = i18n.mark("The recovery key opened the secret storage, but what it holds does not match this account.");
            self.stale = true;
            return .keys_imported;
        },
        .imported => |imported| {
            self.file_form = .none;
            self.note = self.locale.bufPrint(&self.note_buf, "Imported {d} of {d} room keys, {d} failed.", .{ imported.imported, imported.total, imported.failed }) catch null;
            self.stale = true;
            return .keys_imported;
        },
        .done => switch (op) {
            .save_key => self.note = i18n.mark("Recovery key saved. Move the file somewhere safe."),
            .export_keys => {
                self.file_form = .none;
                self.note = i18n.mark("Room keys exported.");
            },
            .bootstrap => {
                self.asks_password = false;
                self.reset = false;
            },
            else => {},
        },
        else => {},
    }
    if (op != .save_key and op != .export_keys) self.stale = true;
    return .consumed;
}

/// `Action.init` copies the request, so the caller can wipe its buffer right after.
fn submit(self: *EncryptionSetup, worker: *Inbox.Worker, op: Op, request: Action.Request) void {
    self.note = null;
    self.failure = null;
    self.unsupported_uia = false;
    const id = worker.submit(request) orelse {
        self.failure = .{ .op = op, .kind = .storage };
        return;
    };
    self.running = .{ .id = id, .op = op };
}

fn bootstrap(self: *EncryptionSetup, worker: *Inbox.Worker, password: ?Text) void {
    self.submit(worker, .bootstrap, .{ .bootstrap_cross_signing = .{ .password = password, .reset = self.reset } });
}

fn enableBackup(self: *EncryptionSetup, worker: *Inbox.Worker, recovery_key: ?Text) void {
    self.submit(worker, .enable_backup, .{ .enable_backup = .{ .recovery_key = recovery_key, .replace = self.replace } });
}

fn say(c: *ui.Context, sys: design.System, message: Text) void {
    ui.text(c, message, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn warn(c: *ui.Context, sys: design.System, message: Text) void {
    ui.text(c, message, .{ .size = sys.size(.label), .color = sys.tokens.warning, .wrap = true });
}

fn button(self: *const EncryptionSetup, c: *ui.Context, sys: design.System, title: Text, variant: anytype) bool {
    return ui.button(c, title, .{ .variant = variant, .size = sys.size(.label), .focusable = true, .disabled = self.running != null }).clicked;
}

fn trimmed(buffer: *const ui.TextBuffer) Text {
    return std.mem.trim(u8, buffer.text(), " \t\r\n");
}

pub fn view(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker, user_id: Text) void {
    self.locale = sys.locale;
    if (!self.visible) {
        self.visible = true;
        self.stale = true;
    }
    const column = ui.div(c).column().wFull().gap(8);
    defer column.end();
    if (self.new_key != null) return self.viewNewKey(c, sys, worker);

    const current = self.step();
    {
        const row = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(8).wrapRows(6);
        defer row.end();
        say(c, sys, switch (current) {
            .checking => if (worker.offline) sys.t("Checking… (offline)") else sys.t("Checking…"),
            .set_up => sys.t("Encryption is not set up for this account."),
            .not_held => sys.t("This device does not hold your encryption identity."),
            .no_backup => sys.t("Cross-signing is ready. Key backup is off on this device."),
            .no_recovery_key => sys.t("Key backup is on, but no recovery key can open it."),
            .ready => sys.t("Cross-signing and key backup are ready."),
        });
        if (ui.button(c, sys.t("Refresh status"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
            // A failed request stays reported: an unfinished backup setup has no recovery key.
            self.stale = true;
        }
    }

    switch (current) {
        .checking => {},
        .set_up => self.viewSetUp(c, sys, worker),
        .not_held => self.viewNotHeld(c, sys, worker, user_id),
        .no_backup, .no_recovery_key => self.viewNoBackup(c, sys, worker),
        .ready => self.viewReady(c, sys, worker),
    }
    self.viewFailure(c, sys, worker);
    if (self.running != null) say(c, sys, sys.t("Working…"));
    if (self.note) |message| ui.text(c, sys.tr(message), .{ .size = sys.size(.label), .color = sys.tokens.info, .wrap = true });
    self.viewKeyFile(c, sys, worker);
}

fn viewSetUp(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    say(c, sys, sys.t("Encryption setup creates your identity, which lets you and others check that your devices are yours. A key backup follows."));
    if (self.asks_password) return self.viewPassword(c, sys, worker);
    if (self.unsupported_uia) return viewUnsupported(c, sys);
    _ = sys.anchor(c, "Set up encryption");
    if (self.button(c, sys, sys.t("Set up encryption"), .primary)) {
        self.reset = false;
        self.bootstrap(worker, null);
    }
}

fn viewUnsupported(c: *ui.Context, sys: design.System) void {
    warn(c, sys, sys.t("This server asks for a sign-in step that Zatrix does not support. Do this step in another Matrix client."));
}

fn viewPassword(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    if (self.wrong_password) warn(c, sys, sys.t("Wrong password. Enter it again."));
    const submitted = sys.field(c, &self.password, sys.t("Account password"), sys.t("Password of your account"), true);
    const row = ui.div(c).row().gap(6);
    defer row.end();
    const clicked = self.button(c, sys, sys.t("Confirm password"), .primary);
    if (self.button(c, sys, sys.t("Cancel"), .ghost)) {
        wipe(&self.password);
        self.asks_password = false;
        self.reset = false;
    } else if ((submitted or clicked) and self.password.text().len > 0 and self.running == null) {
        self.bootstrap(worker, self.password.text());
        wipe(&self.password);
    }
}

fn viewRecoveryField(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker, label: Text) void {
    _ = sys.anchor(c, "Recovery key");
    const submitted = sys.field(c, &self.recovery_key, sys.t("Recovery key"), "EsT… recovery key", true);
    if ((self.button(c, sys, label, .ghost) or submitted) and trimmed(&self.recovery_key).len > 0 and self.running == null) {
        self.submit(worker, .recover, .{ .recover = .{ .recovery_key = trimmed(&self.recovery_key) } });
        wipe(&self.recovery_key);
    }
}

fn viewNotHeld(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker, user_id: Text) void {
    say(c, sys, sys.t("Verify it from one of your other devices, or use your recovery key."));
    _ = sys.anchor(c, "Verify this device");
    if (self.button(c, sys, sys.t("Verify this device"), .primary)) self.submit(worker, .verify, .{ .request_verification = .{ .user_id = user_id } });
    self.viewRecoveryField(c, sys, worker, sys.t("Use recovery key"));
    design.hLine(c, sys.tokens.outline_variant);
    if (self.asks_password) return self.viewPassword(c, sys, worker);
    if (self.unsupported_uia) return viewUnsupported(c, sys);
    if (self.confirm != .reset) {
        if (self.button(c, sys, sys.t("Reset identity…"), .ghost)) self.confirm = .reset;
        return;
    }
    warn(c, sys, sys.t("Resetting replaces your encryption identity. Other users will see that your identity changed, and your other devices must be verified again. Do this only if you cannot verify this device and have no recovery key."));
    const row = ui.div(c).row().gap(6);
    defer row.end();
    if (self.button(c, sys, sys.t("Reset identity"), .danger)) {
        self.confirm = .none;
        self.reset = true;
        self.bootstrap(worker, null);
    }
    if (self.button(c, sys, sys.t("Cancel"), .ghost)) self.confirm = .none;
}

fn viewNoBackup(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    const backup = self.backup.?;
    if ((backup.server and !backup.on) or self.found == .backup) {
        if (backup.replaced) warn(c, sys, sys.t("Another device replaced or deleted the key backup."));
        say(c, sys, sys.t("A key backup exists on the server, but this device does not use it. Connect to it with its recovery key, or replace it."));
        self.viewRecoveryField(c, sys, worker, sys.t("Use recovery key"));
        self.viewReplace(c, sys, worker);
    } else if (self.found == .secret_storage) {
        say(c, sys, sys.t("This account already has secret storage. Enter its recovery key to use it, or replace it."));
        const submitted = sys.field(c, &self.recovery_key, sys.t("Existing recovery key"), "EsT… recovery key", true);
        if ((self.button(c, sys, sys.t("Turn on with this key"), .primary) or submitted) and trimmed(&self.recovery_key).len > 0 and self.running == null) {
            self.replace = false;
            self.enableBackup(worker, trimmed(&self.recovery_key));
            wipe(&self.recovery_key);
        }
        self.viewReplace(c, sys, worker);
    } else {
        say(c, sys, sys.t("Key backup keeps your encrypted history readable on a new device. A recovery key is shown once at the end: have somewhere ready to save it."));
        _ = sys.anchor(c, "Turn on key backup");
        if (self.button(c, sys, if (backup.on) sys.t("Create recovery key") else sys.t("Turn on key backup"), .primary)) {
            self.replace = false;
            self.enableBackup(worker, null);
        }
    }
}

fn viewReplace(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    if (self.confirm != .replace) {
        if (self.button(c, sys, sys.t("Replace backup…"), .ghost)) self.confirm = .replace;
        return;
    }
    warn(c, sys, sys.t("Replacing creates a new backup and a new recovery key. The old recovery key stops working, and keys that are only in the old backup are lost."));
    const row = ui.div(c).row().gap(6);
    defer row.end();
    if (self.button(c, sys, sys.t("Replace and create a new key"), .danger)) {
        self.confirm = .none;
        self.replace = true;
        // The user decided about it, so it is not offered again if this breaks off.
        self.found = .none;
        wipe(&self.recovery_key);
        self.enableBackup(worker, null);
    }
    if (self.button(c, sys, sys.t("Cancel"), .ghost)) self.confirm = .none;
}

fn viewReady(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    const backup = self.backup.?;
    ui.text(c, sys.fmt(c, "{d}/{d} room keys backed up", .{ backup.backed_up, backup.total }), .{ .size = sys.size(.label), .color = sys.tokens.success });
    {
        const row = ui.div(c).row().gap(6).wrapRows(6);
        defer row.end();
        _ = sys.anchor(c, "Back up now");
        if (self.button(c, sys, sys.t("Back up now"), .primary)) self.backUp(worker);
        if (self.confirm != .turn_off and self.button(c, sys, sys.t("Turn off backup…"), .ghost)) self.confirm = .turn_off;
    }
    if (self.confirm == .turn_off) {
        warn(c, sys, sys.t("This device stops adding keys to the backup. The backup and the keys already in it stay on the server, and the recovery key keeps working."));
        const row = ui.div(c).row().gap(6);
        defer row.end();
        if (self.button(c, sys, sys.t("Turn off backup"), .danger)) {
            self.confirm = .none;
            self.submit(worker, .turn_off, .disable_backup);
        }
        if (self.button(c, sys, sys.t("Cancel"), .ghost)) self.confirm = .none;
    }
    _ = sys.anchor(c, "Recover encrypted history");
    self.viewRecoveryField(c, sys, worker, sys.t("Recover encrypted history"));
}

fn describe(op: Op, kind: Action.Failure.Kind) Text {
    return switch (kind) {
        .offline => i18n.mark("You are offline."),
        .network => i18n.mark("The server could not be reached."),
        .rate_limited => i18n.mark("The server asks to wait before trying again."),
        .wrong_recovery_key => if (op == .import_keys) i18n.mark("Wrong passphrase, or not a room key file.") else i18n.mark("That recovery key does not match."),
        .file_exists => i18n.mark("That file already exists. Choose another name."),
        .file => i18n.mark("The file could not be read or written."),
        .forbidden => i18n.mark("The server refused the request."),
        .invalid_state => i18n.mark("The account changed meanwhile. Check the state again."),
        .crypto_unavailable => i18n.mark("The encryption keys of this device are not open."),
        else => i18n.mark("That did not work."),
    };
}

fn viewFailure(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    const failure = self.failure orelse return;
    const what: Text = switch (failure.op) {
        .check => sys.t("Could not check the state of your account."),
        .bootstrap => sys.t("Encryption setup did not finish."),
        .enable_backup => sys.t("Key backup setup did not finish. No recovery key was created."),
        .back_up => sys.t("Backing up did not finish."),
        .turn_off => sys.t("Backup was not turned off."),
        .recover => sys.t("Recovery did not finish."),
        .verify => sys.t("The verification request was not sent."),
        .save_key => sys.t("The recovery key was not saved."),
        .export_keys => sys.t("Room keys were not exported."),
        .import_keys => sys.t("Room keys were not imported."),
    };
    warn(c, sys, what);
    warn(c, sys, sys.tr(describe(failure.op, failure.kind)));
    // Replacing something takes a new confirmation, because the account can change meanwhile.
    if ((failure.op == .bootstrap and self.reset) or (failure.op == .enable_backup and self.replace)) return;
    // A request with a secret is repeated from its field, which was wiped.
    const retry: ?Action.Request = switch (failure.op) {
        .bootstrap => .{ .bootstrap_cross_signing = .{ .reset = self.reset } },
        .enable_backup => if (self.found == .none) .{ .enable_backup = .{} } else null,
        .back_up => .back_up_room_keys,
        .turn_off => .disable_backup,
        else => null,
    };
    if (failure.op != .check and retry == null) {
        if (failure.op != .verify and failure.op != .save_key) say(c, sys, sys.t("Enter it again to retry."));
        return;
    }
    if (!self.button(c, sys, sys.t("Retry"), .primary)) return;
    if (retry) |request| return self.submit(worker, failure.op, request);
    self.failure = null;
    self.stale = true;
}

fn viewNewKey(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    const key = self.new_key.?;
    ui.text(c, sys.t("Your new recovery key"), .{ .size = sys.size(.body), .weight = .semibold });
    warn(c, sys, sys.t("It is shown only now, and Zatrix does not keep it. Save it before you continue: if Zatrix closes or you are signed out, it is lost for good."));
    {
        const box = ui.div(c).wFull().p(10).rounded(sys.radius).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1);
        defer box.end();
        box.c.node(box.index).style.selectable = true;
        // Never read out: screen reader users copy or save it instead.
        ui.access.hide(c, box.index);
        ui.text(c, key, .{ .size = sys.size(.message), .weight = .semibold, .wrap = true });
    }
    {
        const row = ui.div(c).row().gap(6).wrapRows(6);
        defer row.end();
        if (ui.button(c, sys.t("Copy"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
            c.clipboard.write(c.clipboard.ctx, key);
            self.note = sys.t("Copied to the clipboard.");
        }
        if (self.button(c, sys, sys.t("Save to file…"), .ghost)) {
            if (self.pickSave("zatrix-recovery-key.txt")) |path| {
                defer gpa.free(path);
                self.submit(worker, .save_key, .{ .save_recovery_key = .{ .path = path, .recovery_key = key } });
            }
        }
    }
    say(c, sys, sys.t("Copy puts the key on the system clipboard, where other apps can read it."));
    self.viewFailure(c, sys, worker);
    if (self.note) |message| ui.text(c, sys.tr(message), .{ .size = sys.size(.label), .color = sys.tokens.info, .wrap = true });
    if (self.button(c, sys, sys.t("I saved my recovery key"), .primary)) {
        self.forgetKey();
        self.note = null;
        self.failure = null;
        self.stale = true;
    }
}

fn viewKeyFile(self: *EncryptionSetup, c: *ui.Context, sys: design.System, worker: *Inbox.Worker) void {
    design.hLine(c, sys.tokens.outline_variant);
    ui.text(c, sys.t("Room key file"), .{ .size = sys.size(.body), .weight = .semibold });
    switch (self.file_form) {
        .none => {
            const row = ui.div(c).row().gap(6).wrapRows(6);
            defer row.end();
            _ = sys.anchor(c, "Export room keys…");
            if (self.button(c, sys, sys.t("Export room keys…"), .ghost)) self.file_form = .exporting;
            _ = sys.anchor(c, "Import room keys…");
            if (self.button(c, sys, sys.t("Import room keys…"), .ghost)) self.file_form = .importing;
        },
        .exporting => {
            warn(c, sys, sys.t("The file can decrypt your encrypted messages. Keep it private and delete it when you no longer need it."));
            _ = sys.field(c, &self.passphrase, sys.t("Passphrase for the file"), sys.t("At least 8 characters"), true);
            const submitted = sys.field(c, &self.passphrase_again, sys.t("Repeat the passphrase"), sys.t("The same passphrase again"), true);
            const first = self.passphrase.text();
            const long_enough = first.len >= min_passphrase;
            const same = std.mem.eql(u8, first, self.passphrase_again.text());
            if (first.len > 0 and !long_enough) say(c, sys, sys.t("Use at least 8 characters.")) else if (self.passphrase_again.text().len > 0 and !same) say(c, sys, sys.t("The passphrases differ."));
            const row = ui.div(c).row().gap(6);
            defer row.end();
            const clicked = self.button(c, sys, sys.t("Choose file and export"), .primary);
            if ((clicked or submitted) and long_enough and same and self.running == null) {
                if (self.pickSave("zatrix-room-keys.txt")) |path| {
                    defer gpa.free(path);
                    self.submit(worker, .export_keys, .{ .export_room_keys = .{ .path = path, .passphrase = first } });
                    wipe(&self.passphrase);
                    wipe(&self.passphrase_again);
                }
            }
            if (self.button(c, sys, sys.t("Cancel"), .ghost)) {
                wipe(&self.passphrase);
                wipe(&self.passphrase_again);
                self.file_form = .none;
            }
        },
        .importing => {
            const submitted = sys.field(c, &self.import_passphrase, sys.t("Passphrase of the file"), sys.t("Passphrase used for the export"), true);
            const row = ui.div(c).row().gap(6);
            defer row.end();
            const clicked = self.button(c, sys, sys.t("Choose file and import"), .primary);
            if ((clicked or submitted) and self.import_passphrase.text().len > 0 and self.running == null) {
                if (self.pickOpen()) |path| {
                    defer gpa.free(path);
                    self.submit(worker, .import_keys, .{ .import_room_keys = .{ .path = path, .passphrase = self.import_passphrase.text() } });
                    wipe(&self.import_passphrase);
                }
            }
            if (self.button(c, sys, sys.t("Cancel"), .ghost)) {
                wipe(&self.import_passphrase);
                self.file_form = .none;
            }
        },
    }
}

/// Owned by the caller. Null if the user cancels.
fn pickSave(self: *EncryptionSetup, name: Text) ?[]u8 {
    if (self.dialog_path) |path| return gpa.dupe(u8, path) catch null;
    return nanoui.dialog.save(gpa, .{ .title = i18n.mark("Save"), .name = name }) catch {
        self.note = i18n.mark("The dialog to save files is not available on this system.");
        return null;
    };
}

fn pickOpen(self: *EncryptionSetup) ?[]u8 {
    if (self.dialog_path) |path| return gpa.dupe(u8, path) catch null;
    const picked = nanoui.dialog.open(gpa, .{ .title = i18n.mark("Import room keys"), .files = true, .multiple = false }) catch {
        self.note = i18n.mark("The dialog to open files is not available on this system.");
        return null;
    };
    const paths = picked orelse return null;
    defer nanoui.dialog.freePaths(gpa, paths);
    return if (paths.len > 0) gpa.dupe(u8, paths[0]) catch null else null;
}

/// One line in the workspace while a step is open. Returns true to open the settings.
pub fn banner(self: *EncryptionSetup, c: *ui.Context, sys: design.System) bool {
    if (self.banner_dismissed) return false;
    const message: Text = switch (self.step()) {
        .checking, .ready => return false,
        .set_up => sys.t("Encryption is not set up for your account."),
        .not_held => sys.t("This device is not verified."),
        .no_backup => sys.t("Key backup is off on this device."),
        .no_recovery_key => sys.t("Your key backup has no recovery key."),
    };
    ui.key(c, "e2ee-banner");
    const wrap = ui.div(c).column().wFull();
    defer wrap.end();
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10).px(16).py(6).bg(sys.tokens.warning_container);
    design.icon(c, .shield, 15, sys.tokens.on_warning_container);
    ui.text(c, message, .{ .size = sys.size(.label), .weight = .medium, .color = sys.tokens.on_warning_container, .wrap = true });
    ui.spacer(c);
    const open = ui.button(c, sys.t("Review encryption"), .{ .variant = .primary, .size = sys.size(.caption), .focusable = true }).clicked;
    if (ui.button(c, sys.t("Dismiss"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
        self.banner_dismissed = true;
        c.changed = true;
    }
    bar.end();
    design.hLine(c, sys.tokens.outline_variant);
    return open;
}
