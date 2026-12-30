//! Signs in another device from this one with a QR code. The dialog owns the job. It asks the server and
//! the crypto store through the worker, whose access token the job never sees.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Client = @import("../client/QrLogin.zig");
const Dialog = @import("Dialog.zig");
const QrLogin = @import("QrLogin.zig");
const LinkDevice = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

is_open: bool = false,
login: QrLogin = .{},
job: ?std.Io.Future(?Text) = null,
done: std.atomic.Value(bool) = .init(false),
/// Of the session, copied for the job.
base_url: []u8 = &.{},
user_id: []u8 = &.{},
/// The action that answers what the job asks.
asked: ?u64 = null,
is_linked: bool = false,
failure: ?Text = null,

/// Tells the other device too, which can take a moment.
pub fn close(self: *LinkDevice, io: std.Io) void {
    if (self.job) |*job| _ = job.cancel(io);
    self.endJob();
    self.login.deinit();
    self.* = .{};
}

fn endJob(self: *LinkDevice) void {
    self.job = null;
    self.asked = null;
    self.login.endJob();
    gpa.free(self.base_url);
    gpa.free(self.user_id);
    self.base_url = &.{};
    self.user_id = &.{};
}

fn begin(self: *LinkDevice, io: std.Io, session: *const matrix.auth.Session) void {
    self.failure = null;
    self.done.store(false, .monotonic);
    self.launch(io, session) catch {
        self.endJob();
        self.failure = i18n.mark("Cannot start a background task.");
    };
}

fn launch(self: *LinkDevice, io: std.Io, session: *const matrix.auth.Session) !void {
    self.base_url = try gpa.dupe(u8, session.base_url);
    self.user_id = try gpa.dupe(u8, session.user_id);
    self.job = try io.concurrent(run, .{ self, io, self.login.start(self.base_url) });
}

fn run(self: *LinkDevice, io: std.Io, start: Client.Start) ?Text {
    defer self.done.store(true, .release);
    var client = matrix.HttpClient.init(gpa, io);
    defer client.deinit();
    return Client.link(&client, io, self.base_url, self.user_id, start, &self.login.progress, .{}) catch i18n.mark("That did not work. Try again.");
}

/// Called in every frame, also while the dialog is not drawn.
pub fn poll(self: *LinkDevice, io: std.Io, worker: *Inbox.Worker) void {
    const job = if (self.job) |*job| job else return;
    if (self.done.load(.acquire)) {
        self.failure = job.await(io);
        self.is_linked = self.failure == null;
        self.endJob();
        return;
    }
    if (self.asked != null) return;
    const progress = &self.login.progress;
    switch (progress.question.load(.acquire)) {
        .none => {},
        .device_exists => {
            self.asked = worker.submit(.{ .device_exists = .{ .device_id = progress.device_id } });
            if (self.asked == null) progress.answerExists(io, null);
        },
        .secrets => {
            self.asked = worker.submit(.export_secrets);
            if (self.asked == null) progress.answerSecrets(io, null);
        },
    }
}

/// True if the action was from here, also when nobody waits for it anymore.
pub fn complete(self: *LinkDevice, io: std.Io, action: *const Inbox.Action) bool {
    if (action.request != .device_exists and action.request != .export_secrets) return false;
    if (self.asked != action.id) return true;
    self.asked = null;
    const progress = &self.login.progress;
    const outcome = action.outcome.?;
    if (action.request == .device_exists)
        progress.answerExists(io, if (outcome == .exists) outcome.exists else null)
    else
        progress.answerSecrets(io, if (outcome == .login_secrets) outcome.login_secrets else null);
    return true;
}

pub fn view(self: *LinkDevice, c: *ui.Context, sys: design.System, io: std.Io, session: *const matrix.auth.Session) void {
    var dialog = Dialog.begin(c, sys, .{
        .key = "link-device",
        .title = sys.t("Link a new device"),
        .busy = self.job != null,
        .failure = if (self.failure) |text| sys.tr(text) else null,
    });
    defer dialog.end();
    if (self.job != null) {
        c.animating = true;
        self.login.view(c, sys, io, .existing);
    } else if (self.is_linked) {
        ui.text(c, sys.t("The new device is signed in, and it can read your encrypted messages."), .{ .size = sys.size(.body), .wrap = true });
    } else {
        ui.text(c, sys.t("This signs in another device with your account, and gives it the keys of your encrypted messages. Do it only with a device that is yours and in front of you. Nobody else ever needs a code from you."), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
        if (self.login.choose(c, sys, io)) {
            self.begin(io, session);
            c.changed = true;
        }
    }
    dialog.footer(c, sys);
    const label = if (self.job != null) sys.t("Cancel") else if (self.is_linked) sys.t("Done") else sys.t("Close");
    if (ui.button(c, label, .{ .variant = if (self.is_linked) .primary else .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (dialog.closed) {
        self.close(io);
        c.changed = true;
    }
}
