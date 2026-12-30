//! The steps of a sign-in with a QR code, which are nearly the same on the new device and on the one
//! that is signed in: a code to show or to enter, two digits to compare, and a page to approve it on.
//! The sign-in screen and `LinkDevice` own the job and draw the rest.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Client = @import("../client/QrLogin.zig");
const MessageText = @import("MessageText.zig");
const QrView = @import("QrView.zig");
const QrLogin = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Side = enum { new, existing };

progress: Client.Progress = .{},
/// What `progress.code` looks like.
code: ?QrView.Code = null,
digits: ui.TextBuffer = .{},
entry: QrView = .{},
/// The user has the code of the other device.
is_entering: bool = false,
/// The bytes of that code, which the job borrows.
payload: ?[]u8 = null,
browser: enum { waiting, opened, failed } = .waiting,

pub fn deinit(self: *QrLogin) void {
    self.endJob();
    self.entry.deinit();
    self.digits.deinit();
    self.* = .{};
}

/// Wipes what the job used. Only once it has ended.
pub fn endJob(self: *QrLogin) void {
    self.progress.deinit();
    if (self.code) |*code| code.deinit(gpa);
    self.code = null;
    if (self.payload) |payload| QrView.wipe(payload);
    self.payload = null;
    std.crypto.secureZero(u8, self.digits.buf.allocatedSlice());
    self.digits.clear();
    self.entry.clear();
    self.browser = .waiting;
}

/// What the job starts with: the code that was entered, or `server`, which the own code is for.
pub fn start(self: *const QrLogin, server: Text) Client.Start {
    return if (self.payload) |payload| .{ .scan = payload } else .{ .show = server };
}

fn say(c: *ui.Context, sys: design.System, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
}

/// Where a running job is.
pub fn view(self: *QrLogin, c: *ui.Context, sys: design.System, io: std.Io, side: Side) void {
    const progress = &self.progress;
    const is_new = side == .new;
    ui.key(c, "qr-login");
    const group = ui.div(c).column().wFull().gap(10);
    defer group.end();
    switch (progress.step.load(.acquire)) {
        .connecting => say(c, sys, sys.t("Connecting…")),
        .show_code => {
            say(c, sys, if (is_new)
                sys.t("On a device that is signed in, open the list of your devices, choose to link a new one, and scan this code.")
            else
                sys.t("On the new device, choose to sign in with a QR code, and scan this one."));
            if (self.code == null) self.code = QrView.Code.init(gpa, progress.code) catch null;
            if (self.code) |*code| QrView.draw(c, sys, code);
        },
        .enter_digits => {
            say(c, sys, sys.t("Enter the two digits that the other device shows. They prove that nobody else scanned the code."));
            const entered = sys.field(c, &self.digits, sys.t("Digits"), "00", false);
            const text = std.mem.trim(u8, self.digits.text(), " \t\r\n");
            const is_complete = text.len == 2 and std.ascii.isDigit(text[0]) and std.ascii.isDigit(text[1]);
            const is_sent = progress.is_typed.isSet();
            const clicked = ui.button(c, sys.t("Continue"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = !is_complete or is_sent }).clicked;
            if ((clicked or entered) and is_complete) {
                progress.enterDigits(io, text[0..2].*);
                c.changed = true;
            }
        },
        .show_digits => {
            say(c, sys, sys.t("Enter these two digits on the other device:"));
            large(c, sys, &progress.digits);
        },
        .approve => if (is_new) {
            say(c, sys, sys.t("Approve the sign-in on the other device. Its page has to show this code, or asks for it:"));
            large(c, sys, progress.user_code);
        } else {
            if (self.browser == .waiting) self.openPage();
            const failed = self.browser == .failed;
            if (failed) ui.text(c, sys.t("The browser could not be opened."), .{ .size = sys.size(.body), .color = sys.tokens.@"error", .wrap = true });
            say(c, sys, sys.t("Approve the sign-in in your browser. Go on only if the page shows the same code as the new device."));
            if (ui.button(c, sys.t("Open browser again"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true }).clicked) self.openPage();
        },
        .finishing => say(c, sys, if (is_new) sys.t("Signed in. Waiting for the keys of your messages…") else sys.t("The new device is signed in. Giving it the keys of your messages…")),
    }
}

fn openPage(self: *QrLogin) void {
    self.browser = if (MessageText.open_url(self.progress.page)) .opened else .failed;
}

fn large(c: *ui.Context, sys: design.System, text: Text) void {
    const box = ui.div(c).row().wFull().p(12).justifyCenter().rounded(sys.radius).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1);
    defer box.end();
    ui.text(c, c.print("{s}", .{design.clip(text)}), .{ .size = sys.size(.heading), .weight = .bold });
}

/// How the two devices get together. True once the job can start: with `payload`, or else with a code of
/// this device.
pub fn choose(self: *QrLogin, c: *ui.Context, sys: design.System, io: std.Io) bool {
    ui.key(c, "qr-choice");
    const group = ui.div(c).column().wFull().gap(10);
    defer group.end();
    if (self.is_entering) {
        self.payload = self.entry.view(c, sys, io, false) orelse return false;
        return true;
    }
    const row = ui.div(c).row().wFull().gap(8).wrapRows(8);
    defer row.end();
    const wants_code = ui.button(c, sys.t("Show a code"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked;
    if (ui.button(c, sys.t("Enter a code…"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true }).clicked) {
        self.is_entering = true;
        c.changed = true;
    }
    return wants_code;
}
