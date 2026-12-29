//! The form of a bug report or of feedback, a page of the settings.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Backend = @import("../client/Feedback.zig");
const Feedback = @This();
const gpa = std.heap.c_allocator;

const Job = struct {
    arena: std.heap.ArenaAllocator,
    to: Backend.Config,
    report: Backend.Report,
};

const Status = enum { sent, not_configured, refused, unreachable_place, failed };

to: Backend.Config = Backend.config,
kind: usize = 0,
subject: ui.TextBuffer = .{},
description: ui.TextBuffer = .{},
/// Off until the user wants it.
with_diagnostics: bool = false,
status: ?Status = null,
job: ?*Job = null,
future: ?std.Io.Future(Status) = null,
is_finished: std.atomic.Value(bool) = .init(false),

pub fn buffers(self: *Feedback) [2]*ui.TextBuffer {
    return .{ &self.subject, &self.description };
}

/// Gives up what is on its way. Has to come before the form goes or moves.
pub fn close(self: *Feedback, io: std.Io) void {
    if (self.future) |*future| _ = future.cancel(io);
    self.endJob();
    for (self.buffers()) |buffer| buffer.deinit();
    self.* = .{};
}

fn endJob(self: *Feedback) void {
    self.future = null;
    const job = self.job orelse return;
    self.job = null;
    job.arena.deinit();
    gpa.destroy(job);
}

fn submit(self: *Feedback, io: std.Io) void {
    // It stays, for whoever wants to send it in another way.
    if (self.to.endpoint_url == null) {
        self.status = .not_configured;
        return;
    }
    self.start(io) catch {
        self.endJob();
        self.status = .failed;
    };
}

fn start(self: *Feedback, io: std.Io) !void {
    const job = try gpa.create(Job);
    job.* = .{ .arena = .init(gpa), .to = self.to, .report = undefined };
    self.job = job;
    const a = job.arena.allocator();
    job.report = .{
        .kind = if (self.kind == 0) .bug else .feedback,
        .subject = try a.dupe(u8, self.subject.text()),
        .description = try a.dupe(u8, self.description.text()),
        .diagnostics = if (self.with_diagnostics) .{} else null,
    };
    self.is_finished.store(false, .monotonic);
    self.status = null;
    self.future = try io.concurrent(run, .{ self, io, job });
}

fn run(self: *Feedback, io: std.Io, job: *Job) Status {
    defer self.is_finished.store(true, .release);
    return switch (Backend.send(io, job.arena.allocator(), job.to, job.report) catch return .failed) {
        .sent => .sent,
        .not_configured => .not_configured,
        .refused => .refused,
        .unreachable_place => .unreachable_place,
    };
}

fn poll(self: *Feedback, c: *ui.Context, io: std.Io) void {
    if (self.future == null) return;
    if (!self.is_finished.load(.acquire)) return c.frameIn(0.1);
    self.status = self.future.?.await(io);
    self.endJob();
    if (self.status == .sent) for (self.buffers()) |buffer| buffer.set("");
    c.changed = true;
}

pub fn view(self: *Feedback, c: *ui.Context, sys: design.System, io: std.Io) void {
    const tk = sys.tokens;
    self.poll(c, io);
    const is_busy = self.future != null;
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, sys.t("Report a bug & Feedback"), .{ .size = sys.scaleFont(16), .weight = .semibold });
    ui.text(c, sys.t("This goes to the people who make Zatrix, not to your homeserver. Leave out what others should not read."), .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    _ = design.segmented(c, &.{ sys.t("Bug report"), sys.t("Feedback") }, &self.kind);
    _ = sys.field(c, &self.subject, sys.t("Subject"), sys.t("What it is about, in a few words"), false);
    {
        const group = ui.div(c).column().wFull().gap(6);
        defer group.end();
        ui.text(c, sys.t("Description"), .{ .size = sys.scaleFont(12), .weight = .medium });
        const box = ui.div(c).wFull().h(140).scrollY().p(10).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        defer box.end();
        if (box.clicked()) self.description.focus();
        _ = ui.textArea(c, &self.description, .{
            .placeholder = if (self.kind == 0) sys.t("What did you do, what happened, and what did you expect?") else sys.t("What do you like, and what is missing?"),
            .size = 13,
            .submit_on_return = false,
        });
    }
    _ = design.toggle(c, sys.t("Include facts about this program"), &self.with_diagnostics);
    const facts: Backend.Diagnostics = .{};
    ui.text(c, sys.fmt(c, "Zatrix {s} for {s} on {s}, and which parts it was built with. Never accounts, rooms, messages or keys.", .{ facts.version, facts.os, facts.arch }), .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
    const report: Backend.Report = .{ .kind = .bug, .subject = self.subject.text(), .description = self.description.text() };
    if (self.subject.text().len > Backend.max_subject or self.description.text().len > Backend.max_description)
        ui.text(c, sys.t("This text is too long."), .{ .size = 12, .color = tk.@"error", .wrap = true });
    const row = ui.div(c).row().wFull().gap(12).itemsCenter().wrapRows(8);
    defer row.end();
    if (design.actionButton(c, sys, "feedback-submit", .send, if (is_busy) sys.t("Sending…") else sys.t("Submit"), .{ .style = .primary, .enabled = !is_busy and report.isValid() })) self.submit(io);
    if (self.status) |status| ui.text(c, switch (status) {
        .sent => sys.t("Sent. Thank you!"),
        .not_configured => sys.t("Thank you! This version of Zatrix has no place to send it to yet, so nothing was sent. Your text stays here."),
        .refused => sys.t("It was not accepted. Your text stays here."),
        .unreachable_place => sys.t("It could not be sent. Check your connection and try again."),
        .failed => sys.t("Something went wrong here. Try again."),
    }, .{ .size = 12, .color = if (status == .sent) tk.success else tk.info, .wrap = true });
}

const Form = struct {
    feedback: Feedback = .{},

    fn draw(self: *Form, c: *ui.Context) void {
        self.feedback.view(c, design.presets[0], std.testing.io);
    }
};

fn press(t: *ui.Tester) !void {
    try t.clickText("Submit");
    t.settle(0.1);
}

test "the form sends only what is complete, and says that there is no place to send it to" {
    var form: Form = .{};
    defer form.feedback.close(std.testing.io);
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&form, Form.draw), .{ .width = 760, .height = 700 });
    defer t.deinit();
    t.settle(0.1);
    try press(&t);
    try std.testing.expectEqual(null, form.feedback.status);
    form.feedback.subject.set("The list jumps");
    form.feedback.description.set("It moves");
    t.ctx.changed = true;
    t.settle(0.1);
    try press(&t);
    try std.testing.expectEqual(.not_configured, form.feedback.status);
    try std.testing.expect(t.hasText("Thank you! This version of Zatrix has no place to send it to yet, so nothing was sent. Your text stays here."));
    try std.testing.expectEqualStrings("It moves", form.feedback.description.text());
}

test "the form tells what the place answered, and starts anew once it is sent" {
    const TestServer = @import("../session.zig").TestServer;
    const io = std.testing.io;
    var server: TestServer = undefined;
    try server.start(io, struct {
        fn handle(s: *TestServer, _: []const u8, _: []const u8, _: []const u8) TestServer.Reply {
            return .{ .status = if (s.mode.load(.acquire) == 0) "500 Internal Server Error" else "200 OK", .body = "{}" };
        }
    }.handle);
    defer server.deinit();
    var url: [64]u8 = undefined;
    var form: Form = .{ .feedback = .{ .to = .{ .endpoint_url = try server.baseUrl(&url), .allow_loopback_http = true } } };
    defer form.feedback.close(io);
    form.feedback.subject.set("Nice");
    form.feedback.description.set("Keep going");
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&form, Form.draw), .{ .width = 760, .height = 700 });
    defer t.deinit();
    t.settle(0.1);
    for ([_]Status{ .refused, .sent }, [_][]const u8{ "Keep going", "" }, 0..) |wanted, left, mode| {
        server.mode.store(@intCast(mode), .release);
        form.feedback.status = null;
        try press(&t);
        for (0..2000) |_| {
            if (form.feedback.status != null) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            t.ctx.changed = true;
            t.settle(0.05);
        }
        try std.testing.expectEqual(wanted, form.feedback.status);
        try std.testing.expectEqualStrings(left, form.feedback.description.text());
    }
}
