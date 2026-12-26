//! Verifies a device or a person by comparing emojis: a line over whatever is open for a request
//! that came in or was left, and the dialog that leads through it. It submits its own worker actions
//! and consumes their outcomes.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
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

pub fn deinit(self: *Verification) void {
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
        .failed => |failure| self.failed = failure.kind,
        else => {},
    }
    return true;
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
        const who = self.nameOf(c, flow, env.devices);
        ui.text(c, if (self.failed != null)
            "That did not work. Try again."
        else if (is_new)
            c.print("Verification request from {s}", .{who})
        else
            c.print("The verification with {s} is not finished.", .{who}), .{ .size = sys.scaleFont(12), .weight = .medium, .color = tc.fg, .wrap = true });
        words.end();
        if (ui.button(c, if (is_new) "Review" else "Continue", .{ .variant = .primary, .size = 11, .focusable = true }).clicked) {
            self.show(flow.flow_id);
            c.changed = true;
        } else if (ui.button(c, if (is_new) "Decline" else "Cancel", .{ .variant = .ghost, .size = 11, .focusable = true, .disabled = self.running != null }).clicked) {
            self.step(env.worker, flow, .cancel);
        }
    }
    design.hLine(c, sys.tokens.outline_variant);
}

fn step(self: *Verification, worker: *Inbox.Worker, flow: Flow, action: Inbox.Crypto.VerificationAction) void {
    self.submit(worker, .{ .verification_action = .{ .user_id = flow.other_user_id, .flow_id = flow.flow_id, .action = action } });
}

/// Who is on the other side, in words. For a device of the user, never their own Matrix ID.
fn nameOf(self: *const Verification, c: *ui.Context, flow: Flow, devices: ?[]const Device) Text {
    if (!flow.is_self_verification) return design.clip(flow.other_user_id);
    const asked = if (std.mem.eql(u8, self.flow_id orelse "", flow.flow_id)) self.asked_device_id else null;
    const id = flow.other_device_id orelse asked orelse return "your other device";
    for (devices orelse &.{}) |device| if (std.mem.eql(u8, device.device_id, id)) {
        if (device.display_name) |name| if (name.len > 0) return c.print("{s} ({s})", .{ design.clip(name), design.clip(id) });
    };
    return design.clip(id);
}

fn phaseLabel(phase: Flow.Phase) Text {
    return switch (phase) {
        .requested => "Waiting for an answer",
        .received => "New request",
        .ready, .start_received => "Ready to compare",
        .started, .accepted => "Preparing the emojis",
        .keys_exchanged => "Compare the emojis",
        .confirmed => "Waiting for the other side",
        .done => "Verified",
        .cancelled => "Not verified",
    };
}

pub fn view(self: *Verification, c: *ui.Context, sys: design.System, env: Env) void {
    const found: ?Flow = for (env.worker.verifications.items) |flow| {
        if (std.mem.eql(u8, flow.flow_id, self.flow_id orelse "")) break flow;
    } else null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "verification",
        .title = if (found) |flow| if (flow.is_self_verification) "Verify a device of yours" else "Verify a person" else "Verification",
        .subtitle = if (found) |flow| c.print("With {s}", .{self.nameOf(c, flow, env.devices)}) else null,
        .failure = if (self.failed) |kind| c.print("That did not work: {s}.", .{kind.text()}) else null,
    });
    defer dialog.end();
    if (found) |flow| {
        ui.text(c, phaseLabel(flow.phase), .{ .size = 14, .weight = .semibold, .color = switch (flow.phase) {
            .done => sys.tokens.success,
            .cancelled => sys.tokens.warning,
            else => sys.theme.text,
        } });
        ui.text(c, explain(c, flow, self.nameOf(c, flow, env.devices)), .{ .size = 13, .color = sys.tokens.on_surface_variant, .wrap = true });
        if (flow.phase == .keys_exchanged) viewCompared(c, sys, flow);
    } else if (self.failed == null) ui.text(c, "Sending the request…", .{ .size = 13, .color = sys.tokens.on_surface_variant });

    dialog.footer(c, sys);
    if (found) |flow| {
        self.viewSteps(c, env.worker, flow, &dialog);
    } else if (ui.button(c, "Close", .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) dialog.closed = true;
    // The line over the workspace leads back to a flow that is not over.
    if (dialog.closed) {
        self.is_open = false;
        self.failed = null;
        c.changed = true;
    }
}

fn viewSteps(self: *Verification, c: *ui.Context, worker: *Inbox.Worker, flow: Flow, dialog: *Dialog) void {
    const Step = struct { Text, Inbox.Crypto.VerificationAction };
    const back: ?Step = switch (flow.phase) {
        .done, .cancelled => null,
        .received => .{ "Decline", .cancel },
        .keys_exchanged => .{ "They don't match", .mismatch },
        else => .{ "Cancel", .cancel },
    };
    const next: ?Step = switch (flow.phase) {
        .received => .{ "Accept", .accept_request },
        .ready => .{ "Compare emojis", .start_sas },
        .start_received => .{ "Compare emojis", .accept_sas },
        .keys_exchanged => .{ "They match", .confirm },
        else => null,
    };
    const is_busy = self.running != null;
    if (back) |b| if (ui.button(c, b[0], .{ .variant = if (b[1] == .mismatch) .danger else .ghost, .size = 13, .focusable = true, .disabled = is_busy }).clicked) self.step(worker, flow, b[1]);
    if (next) |n| {
        if (ui.button(c, n[0], .{ .variant = .primary, .size = 13, .focusable = true, .disabled = is_busy }).clicked) self.step(worker, flow, n[1]);
    } else if (back == null and ui.button(c, "Done", .{ .variant = .primary, .size = 13, .focusable = true }).clicked) dialog.closed = true;
}

fn viewCompared(c: *ui.Context, sys: design.System, flow: Flow) void {
    const tk = sys.tokens;
    if (flow.emojis) |emojis| {
        const row = ui.div(c).row().wFull().p(8).gap(8).wrapRows(8).justifyCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer row.end();
        for (emojis) |emoji| {
            const cell = ui.div(c).column().w(76).py(6).itemsCenter().gap(2).rounded(design.radii.sm).bg(tk.surface_high).border(tk.outline_variant).borderW(1);
            defer cell.end();
            ui.text(c, emoji.symbol, .{ .size = 24 });
            ui.text(c, emoji.description, .{ .size = 11, .color = tk.on_surface_variant });
        }
    }
    if (flow.decimals) |numbers| {
        const row = ui.div(c).row().wFull().p(8).justifyCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer row.end();
        ui.text(c, c.print("{s} {d} {d} {d}", .{ if (flow.emojis != null) "Or the numbers:" else "Compare the numbers:", numbers[0], numbers[1], numbers[2] }), .{ .size = 13, .weight = .semibold });
    }
}

fn explain(c: *ui.Context, flow: Flow, who: Text) Text {
    return switch (flow.phase) {
        .requested => if (flow.is_self_verification) c.print("Accept the request on {s}.", .{who}) else c.print("{s} has to accept the request.", .{who}),
        .received => "Accept only if you, or the person you want to verify, started this just now.",
        .ready => "Both sides are ready. Have both screens in view, or talk to each other in a way that you trust.",
        .start_received => "The other side waits for you to compare.",
        .started, .accepted => "The other side has to agree to compare.",
        .keys_exchanged => c.print("Does {s} show the same, in the same order?", .{who}),
        .confirmed => "You said that they match. The other side has to say so too.",
        .done => if (flow.is_self_verification) "Both devices trust each other now." else c.print("You know now that you write to {s}.", .{who}),
        .cancelled => why(flow),
    };
}

/// Never the reason in the words of the other side, which could say anything.
fn why(flow: Flow) Text {
    const info = flow.cancel_info orelse return "The verification was cancelled.";
    if (std.mem.eql(u8, info.code, "m.mismatched_sas")) return "The two sides did not show the same. Somebody may be listening in: do not trust the other side, and try again over another network.";
    if (std.mem.eql(u8, info.code, "m.timeout")) return "It took too long. Try again.";
    if (std.mem.eql(u8, info.code, "m.accepted")) return "Another device of yours answered the request.";
    if (std.mem.eql(u8, info.code, "m.user")) return if (info.cancelled_by_us) "You cancelled the verification." else "The other side cancelled the verification.";
    return "The verification did not work. Try again.";
}
