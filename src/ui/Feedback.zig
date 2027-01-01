//! The form of a bug report or of feedback, a page of the settings. It ends in the mail program.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Backend = @import("../client/Feedback.zig");
const MessageText = @import("MessageText.zig");
const Feedback = @This();

const Status = enum { opened, opened_to_paste, no_program, copied };

kind: usize = 0,
subject: ui.TextBuffer = .{},
description: ui.TextBuffer = .{},
steps: ui.TextBuffer = .{},
expected: ui.TextBuffer = .{},
/// The user sees them in the email before it goes out.
with_diagnostics: bool = true,
status: ?Status = null,

pub fn buffers(self: *Feedback) [4]*ui.TextBuffer {
    return .{ &self.subject, &self.description, &self.steps, &self.expected };
}

pub fn close(self: *Feedback) void {
    for (self.buffers()) |buffer| buffer.deinit();
    self.* = .{};
}

fn write(c: *ui.Context, report: Backend.Report) error{OutOfMemory}!Status {
    const email = try Backend.email(c.alloc(), report);
    if (email.paste) |text| c.clipboard.write(c.clipboard.ctx, text);
    if (!MessageText.open_url(email.url)) return .no_program;
    return if (email.paste == null) .opened else .opened_to_paste;
}

fn area(c: *ui.Context, sys: design.System, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8, height: f32) void {
    const tk = sys.tokens;
    const group = ui.div(c).column().wFull().gap(6);
    defer group.end();
    ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium });
    const box = ui.div(c).wFull().h(height).scrollY().p(10).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
    defer box.end();
    if (box.clicked()) buffer.focus();
    _ = ui.textArea(c, buffer, .{ .placeholder = placeholder, .size = sys.size(.body), .submit_on_return = false });
}

pub fn view(self: *Feedback, c: *ui.Context, sys: design.System) void {
    const tk = sys.tokens;
    const is_bug = self.kind == 0;
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, sys.t("Report a bug & Feedback"), .{ .size = sys.size(.title), .weight = .semibold });
    ui.text(c, sys.fmt(c, "This becomes an email to {s} in your mail program. You can read and change it there, and nothing goes out before you send it. We then see your email address.", .{Backend.address}), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    if (sys.anchor(c, "Bug report")) self.kind = 0;
    _ = design.segmented(c, sys, &.{ sys.t("Bug report"), sys.t("Feedback") }, &self.kind);
    _ = sys.field(c, &self.subject, sys.t("Subject"), sys.t("What it is about, in a few words"), false);
    if (is_bug) {
        area(c, sys, &self.description, sys.t("What happened"), sys.t("What did you see? Leave out what others should not read."), 110);
        area(c, sys, &self.steps, sys.t("Steps to reproduce (optional)"), sys.t("1. Open a room\n2. Click…"), 80);
        area(c, sys, &self.expected, sys.t("What you expected (optional)"), sys.t("What should have happened instead?"), 60);
    } else area(c, sys, &self.description, sys.t("Description"), sys.t("What do you like, and what is missing?"), 140);
    _ = design.toggle(c, sys, sys.t("Include facts about this program"), &self.with_diagnostics);
    const facts: Backend.Diagnostics = .{};
    ui.text(c, sys.fmt(c, "Zatrix {s} for {s} on {s}, and which parts it was built with. Never accounts, rooms, messages or keys.", .{ facts.version, facts.os, facts.arch }), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    const report: Backend.Report = .{
        .kind = if (is_bug) .bug else .feedback,
        .subject = self.subject.text(),
        .description = self.description.text(),
        .steps = self.steps.text(),
        .expected = self.expected.text(),
        .diagnostics = if (self.with_diagnostics) facts else null,
    };
    if (report.isTooLong()) ui.text(c, sys.t("This text is too long."), .{ .size = sys.size(.label), .color = tk.@"error", .wrap = true });
    const row = ui.div(c).row().wFull().gap(12).itemsCenter().wrapRows(8);
    if (design.actionButton(c, sys, "feedback-email", .send, sys.t("Write the email"), .{ .style = .primary, .enabled = report.isValid() })) {
        self.status = write(c, report) catch null;
    }
    if (design.actionButton(c, sys, "feedback-copy", .copy, sys.t("Copy the text"), .{ .enabled = report.isValid() })) {
        if (Backend.plain(c.alloc(), report)) |text| {
            c.clipboard.write(c.clipboard.ctx, text);
            self.status = .copied;
        } else |_| {}
    }
    row.end();
    // A mail program that is missing often goes unnoticed here, so the way without one is always named.
    if (self.status) |status| ui.text(c, switch (status) {
        .opened => sys.fmt(c, "Send the email in your mail program. If none opened, copy the text and send it to {s}.", .{Backend.address}),
        .opened_to_paste => sys.fmt(c, "The text is too long for a link, so it was copied. Paste it into the email. If none opened, send it to {s}.", .{Backend.address}),
        .no_program => sys.fmt(c, "No mail program could be opened. Copy the text and send it to {s}.", .{Backend.address}),
        .copied => sys.fmt(c, "Copied. Send it to {s}.", .{Backend.address}),
    }, .{ .size = sys.size(.label), .color = tk.info, .wrap = true });
}

const Form = struct {
    feedback: Feedback = .{},

    fn draw(self: *Form, c: *ui.Context) void {
        self.feedback.view(c, design.presets[0]);
    }
};

const Opened = struct {
    var url: [4096]u8 = undefined;
    var len: usize = 0;
    var is_there = true;

    fn open(text: []const u8) bool {
        len = text.len;
        @memcpy(url[0..len], text);
        return is_there;
    }
};

fn press(t: *ui.Tester, label: []const u8) !void {
    t.ctx.changed = true;
    t.settle(0.1);
    try t.clickText(label);
    t.settle(0.1);
}

test "the form opens only a complete email, and keeps the text" {
    const before = MessageText.open_url;
    defer MessageText.open_url = before;
    MessageText.open_url = Opened.open;
    Opened.len = 0;
    Opened.is_there = true;
    var form: Form = .{};
    defer form.feedback.close();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&form, Form.draw), .{ .width = 760, .height = 900 });
    defer t.deinit();
    try press(&t, "Write the email");
    try std.testing.expect(form.feedback.status == null and Opened.len == 0);
    form.feedback.subject.set("The list jumps");
    form.feedback.description.set("It moves");
    form.feedback.expected.set("Rest");
    try press(&t, "Write the email");
    try std.testing.expectEqual(.opened, form.feedback.status);
    const url = Opened.url[0..Opened.len];
    try std.testing.expect(std.mem.startsWith(u8, url, "mailto:report@zatrix.org?subject=%5BBug%5D%20The%20list%20jumps&body="));
    for ([_][]const u8{ "It%20moves", "Rest", "ABOUT%20THIS%20PROGRAM" }) |part| try std.testing.expect(std.mem.find(u8, url, part) != null);
    try std.testing.expectEqualStrings("It moves", form.feedback.description.text());

    Opened.is_there = false;
    try press(&t, "Write the email");
    try std.testing.expect(t.hasText("No mail program could be opened. Copy the text and send it to report@zatrix.org."));
    form.feedback.with_diagnostics = false;
    try press(&t, "Copy the text");
    try std.testing.expect(std.mem.startsWith(u8, t.clipboard.items, "To: report@zatrix.org\nSubject: [Bug] The list jumps\n"));
    try std.testing.expect(std.mem.find(u8, t.clipboard.items, "ABOUT THIS PROGRAM") == null);
}

test "a long report is copied to paste into the email" {
    const before = MessageText.open_url;
    defer MessageText.open_url = before;
    MessageText.open_url = Opened.open;
    Opened.is_there = true;
    var form: Form = .{ .feedback = .{ .kind = 1 } };
    defer form.feedback.close();
    form.feedback.subject.set("Nice");
    form.feedback.description.set(&@as([3000]u8, @splat('a')));
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&form, Form.draw), .{ .width = 760, .height = 900 });
    defer t.deinit();
    try press(&t, "Write the email");
    try std.testing.expectEqual(.opened_to_paste, form.feedback.status);
    try std.testing.expect(std.mem.find(u8, t.clipboard.items, "MY FEEDBACK\naaaa") != null);
}
