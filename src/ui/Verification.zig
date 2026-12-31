//! Verifies a device or a person with a QR code or by comparing emojis: a line over whatever is open for a request
//! that came in or was left, and the dialog that leads through it. It submits its own worker actions
//! and consumes their outcomes.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const QrView = @import("QrView.zig");
const Device = @import("Devices.zig").Device;
const Verification = @This();
const Flow = Inbox.Crypto.Verification;
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Env = struct {
    worker: *Inbox.Worker,
    /// Those of the user, once they are read.
    devices: ?[]const Device,
};

is_open: bool = false,
/// The ID of the flow in the dialog. Null until the request was sent.
flow_id: ?[]u8 = null,
/// The device that `flow_id` asked. The flow itself names it only once it answered.
asked_device_id: ?[]u8 = null,
/// The request or the step that is on its way.
running: ?u64 = null,
failed: ?Inbox.Action.Failure.Kind = null,
/// The code of this device, once the flow is ready. It is asked for once.
code: ?QrView.Code = null,
is_code_asked: bool = false,
/// The code of the other device, while the form for it is open.
entry: QrView = .{},
is_entering: bool = false,

pub fn deinit(self: *Verification) void {
    if (self.code) |*code| code.deinit(gpa);
    self.entry.deinit();
    if (self.flow_id) |id| gpa.free(id);
    if (self.asked_device_id) |id| gpa.free(id);
    self.* = .{};
}

/// Sends a `request_verification` or `request_room_verification`, and opens the dialog.
pub fn start(self: *Verification, worker: *Inbox.Worker, request: Inbox.Action.Request) void {
    self.deinit();
    self.is_open = true;
    self.submit(worker, request);
}

/// Opens the dialog for a flow that is there.
pub fn show(self: *Verification, flow_id: Text) void {
    if (std.mem.eql(u8, self.flow_id orelse "", flow_id)) {
        self.is_open = true;
        self.failed = null;
        return;
    }
    const copy = gpa.dupe(u8, flow_id) catch return;
    self.deinit();
    self.flow_id = copy;
    self.is_open = true;
}

fn submit(self: *Verification, worker: *Inbox.Worker, request: Inbox.Action.Request) void {
    self.running = worker.submit(request);
    self.failed = if (self.running == null) .internal else null;
}

/// True if the action was from here.
pub fn complete(self: *Verification, action: *const Inbox.Action) bool {
    if (self.running != action.id) return false;
    self.running = null;
    switch (action.outcome.?) {
        .verification => |sent| {
            if (self.flow_id) |old| gpa.free(old);
            self.flow_id = gpa.dupe(u8, sent.flow_id) catch null;
            const asked = if (action.request == .request_verification) action.request.request_verification.device_id else null;
            if (self.asked_device_id) |old| gpa.free(old);
            self.asked_device_id = if (asked) |id| gpa.dupe(u8, id) catch null else null;
        },
        .qr_payload => |payload| self.code = QrView.Code.init(gpa, payload) catch null,
        // Without a code there still are the emojis.
        .failed => |failure| if (action.request != .verification_qr) {
            self.failed = failure.kind;
        },
        else => {},
    }
    return true;
}

/// Forgets the codes once their flow left `ready`. Called in every frame, also while the dialog is closed.
pub fn poll(self: *Verification, worker: *const Inbox.Worker) void {
    for (worker.verifications.items) |flow| {
        if (flow.phase == .ready and std.mem.eql(u8, flow.flow_id, self.flow_id orelse "")) return;
    }
    if (self.code) |*code| code.deinit(gpa);
    self.code = null;
    self.entry.deinit();
    self.is_entering = false;
}

/// The newest flow that is not over.
pub fn pending(flows: []const Flow) ?Flow {
    var index = flows.len;
    while (index > 0) {
        index -= 1;
        if (flows[index].phase != .done and flows[index].phase != .cancelled) return flows[index];
    }
    return null;
}

/// One line for the flow that waits, while the dialog is closed.
pub fn banner(self: *Verification, c: *ui.Context, sys: design.System, env: Env) void {
    if (self.is_open) return;
    const flow = pending(env.worker.verifications.items) orelse return;
    const is_new = flow.phase == .received;
    const tc = design.toneColors(sys, .info);
    ui.key(c, "verification-banner");
    const wrap = ui.div(c).column().wFull();
    defer wrap.end();
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(10).px(16).py(6).bg(tc.bg);
        defer bar.end();
        design.icon(c, .shield, 15, tc.fg);
        const words = ui.div(c).column().grow().minW(0);
        const who = self.nameOf(c, sys, flow, env);
        ui.text(c, if (self.failed != null)
            sys.t("That did not work. Try again.")
        else if (is_new)
            sys.fmt(c, "Verification request from {s}", .{who})
        else
            sys.fmt(c, "The verification with {s} is not finished.", .{who}), .{ .size = sys.size(.label), .weight = .medium, .color = tc.fg, .wrap = true });
        words.end();
        if (ui.button(c, if (is_new) sys.t("Review") else sys.t("Continue"), .{ .variant = .primary, .size = sys.size(.caption), .focusable = true }).clicked) {
            self.show(flow.flow_id);
            c.changed = true;
        } else if (ui.button(c, if (is_new) sys.t("Decline") else sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true, .disabled = self.running != null }).clicked) {
            self.step(env.worker, flow, .cancel);
        }
    }
    design.hLine(c, sys.tokens.outline_variant);
}

fn step(self: *Verification, worker: *Inbox.Worker, flow: Flow, action: Inbox.Crypto.VerificationAction) void {
    self.submit(worker, .{ .verification_action = .{ .user_id = flow.other_user_id, .flow_id = flow.flow_id, .action = action } });
}

/// Who is on the other side, in words. For a device of the user, never their own Matrix ID.
fn nameOf(self: *const Verification, c: *ui.Context, sys: design.System, flow: Flow, env: Env) Text {
    if (!flow.is_self_verification) return design.knownPerson(c, env.worker.rooms.items, flow.other_user_id).name;
    const asked = if (std.mem.eql(u8, self.flow_id orelse "", flow.flow_id)) self.asked_device_id else null;
    const id = flow.other_device_id orelse asked orelse return sys.t("your other device");
    for (env.devices orelse &.{}) |device| if (std.mem.eql(u8, device.device_id, id)) {
        if (device.display_name) |name| if (name.len > 0) return c.print("{s} ({s})", .{ design.clip(name), design.clip(id) });
    };
    return design.clip(id);
}

fn phaseLabel(phase: Flow.Phase) Text {
    return switch (phase) {
        .requested => i18n.mark("Waiting for an answer"),
        .received => i18n.mark("New request"),
        .ready, .start_received => i18n.mark("Ready to compare"),
        .started, .accepted => i18n.mark("Preparing the emojis"),
        .qr_scanned => i18n.mark("Your code was scanned"),
        .keys_exchanged => i18n.mark("Compare the emojis"),
        .confirmed, .qr_reciprocated => i18n.mark("Waiting for the other side"),
        .done => i18n.mark("Verified"),
        .cancelled => i18n.mark("Not verified"),
    };
}

pub fn view(self: *Verification, c: *ui.Context, sys: design.System, io: std.Io, env: Env) void {
    const found: ?Flow = for (env.worker.verifications.items) |flow| {
        if (std.mem.eql(u8, flow.flow_id, self.flow_id orelse "")) break flow;
    } else null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "verification",
        .title = if (found) |flow| if (flow.is_self_verification) sys.t("Verify a device of yours") else sys.t("Verify a person") else sys.t("Verification"),
        // A name can be faked, and here the user vouches for the ID.
        .subtitle = if (found) |flow| sys.fmt(c, "With {s}", .{if (flow.is_self_verification) self.nameOf(c, sys, flow, env) else c.print("{s} ({s})", .{ self.nameOf(c, sys, flow, env), design.clip(flow.other_user_id) })}) else null,
        .failure = if (self.failed) |kind| if (kind == .invalid_request and self.is_entering)
            sys.t("This is not a code for this verification. Take the one that the other device shows right now.")
        else
            sys.fmt(c, "That did not work: {s}.", .{sys.tr(kind.text())}) else null,
    });
    defer dialog.end();
    if (found) |flow| {
        ui.text(c, sys.tr(phaseLabel(flow.phase)), .{ .size = sys.size(.message), .weight = .semibold, .color = switch (flow.phase) {
            .done => sys.tokens.success,
            .cancelled => sys.tokens.warning,
            else => sys.theme.text,
        } });
        ui.text(c, explain(c, sys, flow, self.nameOf(c, sys, flow, env)), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
        if (flow.phase == .keys_exchanged) viewCompared(c, sys, flow);
        if (flow.phase == .ready) self.viewCodes(c, sys, io, env.worker, flow);
    } else if (self.failed == null) ui.text(c, sys.t("Sending the request…"), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant });

    dialog.footer(c, sys);
    if (found) |flow| {
        self.viewSteps(c, sys, env.worker, flow, &dialog);
    } else if (ui.button(c, sys.t("Close"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    // The line over the workspace leads back to a flow that is not over.
    if (dialog.closed) {
        self.is_open = false;
        self.failed = null;
        self.entry.clear();
        c.changed = true;
    }
}

fn viewCodes(self: *Verification, c: *ui.Context, sys: design.System, io: std.Io, worker: *Inbox.Worker, flow: Flow) void {
    if (flow.can_show_qr and !self.is_code_asked and self.running == null) {
        self.is_code_asked = true;
        self.submit(worker, .{ .verification_qr = .{ .user_id = flow.other_user_id, .flow_id = flow.flow_id } });
    }
    if (flow.can_show_qr) if (self.code) |*code| if (!self.is_entering) QrView.draw(c, sys, code);
    if (!flow.can_scan_qr) return;
    if (!self.is_entering) {
        if (ui.button(c, sys.t("Enter a code…"), .{ .variant = .secondary, .size = sys.size(.body), .focusable = true }).clicked) {
            self.is_entering = true;
            c.changed = true;
        }
    } else if (self.entry.view(c, sys, io, self.running != null)) |payload| {
        defer QrView.wipe(payload);
        self.submit(worker, .{ .scan_verification_qr = .{ .user_id = flow.other_user_id, .flow_id = flow.flow_id, .payload = payload } });
    }
}

fn viewSteps(self: *Verification, c: *ui.Context, sys: design.System, worker: *Inbox.Worker, flow: Flow, dialog: *Dialog) void {
    const Step = struct { Text, Inbox.Crypto.VerificationAction };
    const back: ?Step = switch (flow.phase) {
        .done, .cancelled => null,
        .received => .{ sys.t("Decline"), .cancel },
        .keys_exchanged => .{ sys.t("They don't match"), .mismatch },
        .qr_scanned => .{ sys.t("No, cancel"), .cancel },
        else => .{ sys.t("Cancel"), .cancel },
    };
    const next: ?Step = switch (flow.phase) {
        .received => .{ sys.t("Accept"), .accept_request },
        .ready => .{ sys.t("Compare emojis"), .start_sas },
        .start_received => .{ sys.t("Compare emojis"), .accept_sas },
        .keys_exchanged => .{ sys.t("They match"), .confirm },
        .qr_scanned => .{ sys.t("Yes, it worked"), .confirm_scanning },
        else => null,
    };
    const is_busy = self.running != null;
    if (back) |b| if (ui.button(c, b[0], .{ .variant = if (b[1] == .mismatch) .danger else .ghost, .size = sys.size(.body), .focusable = true, .disabled = is_busy }).clicked) self.step(worker, flow, b[1]);
    if (next) |n| {
        if (ui.button(c, n[0], .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = is_busy }).clicked) self.step(worker, flow, n[1]);
    } else if (back == null and ui.button(c, sys.t("Done"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
}

fn viewCompared(c: *ui.Context, sys: design.System, flow: Flow) void {
    const tk = sys.tokens;
    if (flow.emojis) |emojis| {
        const row = ui.div(c).row().wFull().p(8).gap(8).wrapRows(8).justifyCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer row.end();
        for (emojis) |emoji| {
            const cell = ui.div(c).column().w(76).py(6).itemsCenter().gap(2).rounded(sys.radius_sm).bg(tk.surface_high).border(tk.outline_variant).borderW(1);
            defer cell.end();
            ui.text(c, emoji.symbol, .{ .size = 24 });
            ui.text(c, emoji.description, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        }
    }
    if (flow.decimals) |numbers| {
        const row = ui.div(c).row().wFull().p(8).justifyCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer row.end();
        ui.text(c, c.print("{s} {d} {d} {d}", .{ if (flow.emojis != null) sys.t("Or the numbers:") else sys.t("Compare the numbers:"), numbers[0], numbers[1], numbers[2] }), .{ .size = sys.size(.body), .weight = .semibold });
    }
}

fn explain(c: *ui.Context, sys: design.System, flow: Flow, who: Text) Text {
    return switch (flow.phase) {
        .requested => if (flow.is_self_verification) sys.fmt(c, "Accept the request on {s}.", .{who}) else sys.fmt(c, "{s} has to accept the request.", .{who}),
        .received => sys.t("Accept only if you, or the person you want to verify, started this just now."),
        .ready => if (flow.can_show_qr) sys.fmt(c, "Scan this code with {s}, or compare emojis.", .{who}) else if (flow.can_scan_qr) sys.fmt(c, "Enter the code that {s} shows, or compare emojis.", .{who}) else sys.t("Both sides are ready. Have both screens in view, or talk to each other in a way that you trust."),
        .start_received => sys.t("The other side waits for you to compare."),
        .started, .accepted => sys.t("The other side has to agree to compare."),
        .keys_exchanged => sys.fmt(c, "Does {s} show the same, in the same order?", .{who}),
        .qr_scanned => sys.fmt(c, "Does {s} say that the scan worked?", .{who}),
        .qr_reciprocated => sys.fmt(c, "The code is right. Say on {s} that the scan worked.", .{who}),
        .confirmed => sys.t("You said that they match. The other side has to say so too."),
        .done => if (flow.is_self_verification) sys.t("Both devices trust each other now.") else sys.fmt(c, "You know now that you write to {s}.", .{who}),
        .cancelled => sys.tr(why(flow)),
    };
}

/// Never the reason in the words of the other side, which could say anything.
fn why(flow: Flow) Text {
    const info = flow.cancel_info orelse return i18n.mark("The verification was cancelled.");
    if (std.mem.eql(u8, info.code, "m.mismatched_sas")) return i18n.mark("The two sides did not show the same. Somebody may be listening in: do not trust the other side, and try again over another network.");
    if (std.mem.eql(u8, info.code, "m.key_mismatch")) return i18n.mark("The keys in the code are not the ones of the other side. Somebody may be listening in: do not trust the other side, and try again over another network.");
    if (std.mem.eql(u8, info.code, "m.timeout")) return i18n.mark("It took too long. Try again.");
    if (std.mem.eql(u8, info.code, "m.accepted")) return i18n.mark("Another device of yours answered the request.");
    if (std.mem.eql(u8, info.code, "m.user")) return if (info.cancelled_by_us) i18n.mark("You cancelled the verification.") else i18n.mark("The other side cancelled the verification.");
    return i18n.mark("The verification did not work. Try again.");
}
