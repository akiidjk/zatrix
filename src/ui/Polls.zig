//! Polls in the conversation: the card that shows and takes votes, the dialog that makes or edits one,
//! and the question before one ends.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const MessageActions = @import("MessageActions.zig");
const Client = Inbox.Polls;
const Kind = Inbox.Action.Relations.Kind;
const Polls = @This();
const Text = []const u8;

const min_answers = 2;
/// An event has at most 64 KiB, encryption adds a third, and an edit has all texts four times.
const max_question = 1000;
const max_answer = 340;

/// Owns the strings of `open`.
arena: std.heap.ArenaAllocator = .init(@import("../session.zig").zeroing_gpa),
open: ?struct {
    room: Text,
    /// The poll that is edited or ended. Null for a new one.
    event_id: ?Text = null,
    kind: enum { form, end } = .form,
    unstable: bool = false,
    max_selections: usize = 1,
} = null,
question: ui.TextBuffer = .{},
answers: [Client.max_answers]ui.TextBuffer = @splat(.{}),
/// The IDs of the answers that the edited poll has already. A vote names its answer by the ID.
ids: [Client.max_answers]?Text = @splat(null),
count: usize = min_answers,
shows_votes: usize = 0,
sending: ?u64 = null,
failure: ?Inbox.Action.Failure.Kind = null,
/// Of the last request, and what it said. The same request again keeps its ID, so the server cannot
/// get it twice.
transaction_id: [32]u8 = @splat('0'),
sent_hash: ?u64 = null,

pub fn deinit(self: *Polls) void {
    self.question.deinit();
    for (&self.answers) |*answer| answer.deinit();
    self.arena.deinit();
}

pub fn buffers(self: *Polls) [Client.max_answers + 1]*ui.TextBuffer {
    var list: [Client.max_answers + 1]*ui.TextBuffer = undefined;
    list[0] = &self.question;
    for (&self.answers, list[1..]) |*answer, *buffer| buffer.* = answer;
    return list;
}

pub fn close(self: *Polls) void {
    self.open = null;
    self.question.set("");
    for (&self.answers) |*answer| answer.set("");
    self.ids = @splat(null);
    self.count = min_answers;
    self.shows_votes = 0;
    self.sending = null;
    self.failure = null;
    self.sent_hash = null;
    _ = self.arena.reset(.free_all);
}

pub fn create(self: *Polls, c: *ui.Context, room: Text) void {
    self.close();
    self.open = .{ .room = self.arena.allocator().dupe(u8, room) catch return };
    self.question.focus();
    c.changed = true;
}

pub fn edit(self: *Polls, c: *ui.Context, room: Text, event_id: Text, poll: Client.Poll) void {
    self.close();
    self.startEdit(room, event_id, poll) catch return self.close();
    self.question.focus();
    c.changed = true;
}

fn startEdit(self: *Polls, room: Text, event_id: Text, poll: Client.Poll) !void {
    const a = self.arena.allocator();
    for (poll.answers, 0..) |answer, index| {
        self.ids[index] = try a.dupe(u8, answer.id);
        self.answers[index].set(answer.text);
    }
    self.question.set(poll.question);
    self.count = @max(min_answers, poll.answers.len);
    self.shows_votes = @intFromBool(!poll.disclosed);
    self.open = .{ .room = try a.dupe(u8, room), .event_id = try a.dupe(u8, event_id), .unstable = poll.unstable, .max_selections = poll.max_selections };
}

pub fn end(self: *Polls, c: *ui.Context, room: Text, event_id: Text) void {
    self.close();
    const a = self.arena.allocator();
    self.open = .{ .room = a.dupe(u8, room) catch return, .event_id = a.dupe(u8, event_id) catch return, .kind = .end };
    c.changed = true;
}

/// Takes the answer to a request of the dialog. False if it is about something else.
pub fn complete(self: *Polls, action: *const Inbox.Action) bool {
    if (self.sending == null or self.sending.? != action.id) return false;
    self.sending = null;
    if (action.outcome.? == .failed) self.failure = action.outcome.?.failed.kind else self.close();
    return true;
}

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    /// The messages of the room that is shown, for the result of a poll that ends.
    messages: []const Inbox.Message,
};

pub fn view(self: *Polls, c: *ui.Context, sys: design.System, env: Env) void {
    const open = self.open orelse return;
    const failure: ?Text = if (self.failure) |kind| sys.fmt(c, "Could not {s}: {s}. Try again.", .{ if (open.kind == .end) sys.t("end the poll") else if (open.event_id != null) sys.t("save the poll") else sys.t("create the poll"), sys.tr(kind.text()) }) else null;
    if (open.kind == .end) self.viewEnd(c, sys, env, failure) else self.viewForm(c, sys, env, failure);
}

fn viewForm(self: *Polls, c: *ui.Context, sys: design.System, env: Env, failure: ?Text) void {
    const open = self.open.?;
    const busy = self.sending != null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "poll-form",
        .title = if (open.event_id == null) sys.t("Create a poll") else sys.t("Edit poll"),
        .size = .medium,
        .busy = busy,
        .failure = failure,
    });
    defer dialog.end();
    var entered = Dialog.field(c, sys, &self.question, sys.t("Question"), sys.t("What is it about?"), if (self.question.text().len > max_question) sys.t("This question is too long.") else null);
    var remove: ?usize = null;
    for (0..self.count) |index| {
        ui.key(c, c.print("poll-answer:{d}", .{index}));
        const row = ui.div(c).row().wFull().gap(6).itemsEnd();
        defer row.end();
        const box = ui.div(c).column().grow().minW(0);
        const text = self.answers[index].text();
        const problem: ?Text = if (text.len > max_answer) sys.t("This option is too long.") else if (self.isRepeated(index)) sys.t("This option is there twice.") else null;
        if (Dialog.field(c, sys, &self.answers[index], sys.fmt(c, "Option {d}", .{index + 1}), "", problem)) entered = true;
        box.end();
        if (self.count > min_answers and design.iconButton(c, "remove", .close, false, sys, sys.fmt(c, "Remove option {d}", .{index + 1}))) remove = index;
    }
    if (remove) |index| self.removeAnswer(index);
    if (self.count < Client.max_answers) {
        if (ui.button(c, sys.t("Add option"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) {
            self.answers[self.count].focus();
            self.count += 1;
            c.changed = true;
        }
    } else ui.text(c, sys.t("A poll has at most 20 options."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    {
        const group = ui.div(c).column().wFull().gap(6);
        defer group.end();
        ui.text(c, sys.t("Votes"), .{ .size = sys.size(.label), .weight = .medium, .color = sys.tokens.on_surface_variant });
        _ = design.segmented(c, sys, &.{ sys.t("Show while open"), sys.t("Hide until it ends") }, &self.shows_votes);
        ui.text(c, sys.t("A vote is never secret: every app in the room can read who voted for what."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
    }
    if (open.event_id != null) ui.text(c, sys.t("Votes for an option that you remove no longer count. Votes for one that you rename stay."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    const valid = self.isValid();
    const label: Text = if (busy) sys.t("Sending…") else if (open.event_id == null) sys.t("Create poll") else sys.t("Save poll");
    const pressed = ui.button(c, label, .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = !valid or busy }).clicked;
    if (dialog.closed) {
        self.close();
        c.changed = true;
    } else if (valid and !busy and (pressed or entered)) self.submitForm(c, env) catch {
        self.failure = .internal;
    };
}

fn trimmed(buffer: *ui.TextBuffer) Text {
    return std.mem.trim(u8, buffer.text(), " \t\r\n");
}

/// Empty options are left out.
fn isValid(self: *Polls) bool {
    const question = trimmed(&self.question);
    if (question.len == 0 or self.question.text().len > max_question) return false;
    var filled: usize = 0;
    for (0..self.count) |index| {
        if (self.answers[index].text().len > max_answer or self.isRepeated(index)) return false;
        filled += @intFromBool(trimmed(&self.answers[index]).len > 0);
    }
    return filled >= min_answers;
}

fn isRepeated(self: *Polls, index: usize) bool {
    const text = trimmed(&self.answers[index]);
    if (text.len == 0) return false;
    for (0..index) |other| if (std.mem.eql(u8, trimmed(&self.answers[other]), text)) return true;
    return false;
}

fn removeAnswer(self: *Polls, index: usize) void {
    // The buffers keep their memory and undo history, so only what they hold moves.
    for (index..self.count - 1) |at| {
        self.answers[at].set(self.answers[at + 1].text());
        self.ids[at] = self.ids[at + 1];
    }
    self.count -= 1;
    self.answers[self.count].set("");
    self.ids[self.count] = null;
}

fn submitForm(self: *Polls, c: *ui.Context, env: Env) !void {
    const open = self.open.?;
    const a = c.alloc();
    var answers: std.ArrayList(std.meta.Elem(@FieldType(Client.Draft, "answers"))) = .empty;
    for (0..self.count) |index| {
        const text = trimmed(&self.answers[index]);
        if (text.len == 0) continue;
        // A random ID, so that an option added later never takes over the votes of a removed one.
        if (self.ids[index] == null) self.ids[index] = try self.arena.allocator().dupe(u8, matrix.send.newTransactionId(env.io)[0..16]);
        try answers.append(a, .{ .id = self.ids[index].?, .text = text });
    }
    const draft: Client.Draft = .{
        .question = trimmed(&self.question),
        .answers = answers.items,
        .disclosed = self.shows_votes == 0,
        .max_selections = @min(open.max_selections, answers.items.len),
        .unstable = open.unstable,
    };
    try self.send(c, env, if (open.event_id) |event_id| .{ .poll_edit = .{ .event_id = event_id, .draft = draft } } else .{ .poll_start = draft });
}

fn send(self: *Polls, c: *ui.Context, env: Env, kind: Kind) !void {
    const hash = std.hash.Wyhash.hash(0, try Inbox.Action.Relations.content(c.alloc(), kind, "", null, &.{}, ""));
    if (self.sent_hash != hash) self.transaction_id = matrix.send.newTransactionId(env.io);
    self.sent_hash = hash;
    self.sending = env.worker.submit(.{ .send_relation = .{ .room_id = self.open.?.room, .kind = kind, .transaction_id = self.transaction_id } });
    self.failure = if (self.sending == null) .internal else null;
    c.changed = true;
}

fn viewEnd(self: *Polls, c: *ui.Context, sys: design.System, env: Env, failure: ?Text) void {
    const open = self.open.?;
    const poll: ?Client.Poll = for (env.messages) |m| {
        if (std.mem.eql(u8, m.event_id orelse continue, open.event_id.?)) break m.poll;
    } else null;
    const busy = self.sending != null;
    var dialog = Dialog.begin(c, sys, .{ .key = "poll-end", .title = sys.t("End this poll?"), .busy = busy, .failure = failure });
    defer dialog.end();
    if (poll) |found| ui.text(c, found.question, .{ .size = sys.size(.body), .weight = .semibold, .wrap = true });
    ui.text(c, if (poll == null)
        sys.t("This poll is no longer there.")
    else if (poll.?.ended)
        sys.t("This poll has ended already.")
    else
        sys.t("Nobody can vote after that, and everyone in the room sees the result. A poll cannot start again."), .{ .size = sys.size(.body), .color = sys.tokens.on_surface_variant, .wrap = true });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    const can_end = !busy and poll != null and !poll.?.ended;
    if (ui.button(c, if (busy) sys.t("Sending…") else sys.t("End poll"), .{ .variant = .danger, .size = sys.size(.body), .focusable = true, .disabled = !can_end }).clicked and can_end) {
        self.submitEnd(c, env, open.event_id.?, poll.?) catch {
            self.failure = .internal;
        };
    }
    if (dialog.closed) {
        self.close();
        c.changed = true;
    }
}

fn submitEnd(self: *Polls, c: *ui.Context, env: Env, event_id: Text, poll: Client.Poll) !void {
    const a = c.alloc();
    const results = try a.alloc(std.meta.Elem(@FieldType(Client.End, "results")), poll.answers.len);
    for (poll.answers, results) |answer, *entry| entry.* = .{ .id = answer.id, .votes = answer.votes };
    const summary = try std.fmt.allocPrint(a, "The poll has ended. {s}{s}", .{ if (poll.voters > 0) "Top answer: " else "", try poll.result(a) });
    try self.send(c, env, .{ .poll_end = .{ .event_id = event_id, .summary = summary, .results = results, .unstable = poll.unstable } });
}

/// The poll in the place of the text of its message. `actions` is null in a preview.
pub fn card(c: *ui.Context, sys: design.System, m: Inbox.Message, poll: Client.Poll, actions: ?*MessageActions) void {
    const tk = sys.tokens;
    const env = if (actions) |a| a.env else null;
    const is_open = env != null and env.?.can_send and m.isStored() and !poll.ended;
    ui.key(c, "poll");
    const box = ui.div(c).column().wFull().maxW(520).p(12).gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer box.end();
    // NanoUI lets a list hold elements, and takes a group for one element.
    ui.access.describe(c, box.index, .{ .role = .list, .label = sys.fmt(c, "Poll: {s}", .{poll.question}) });
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
        defer head.end();
        design.statusChip(c, sys, if (poll.ended) sys.t("Poll ended") else sys.t("Poll"), if (poll.ended) .neutral else .info);
        ui.text(c, if (poll.ended)
            sys.t("Final result")
        else if (!poll.disclosed)
            sys.t("Results hidden until poll ends")
        else if (poll.max_selections > 1)
            sys.fmt(c, "Choose up to {d}", .{poll.max_selections})
        else
            sys.t("Results show while it is open"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    }
    ui.text(c, poll.question, .{ .size = sys.size(.message), .weight = .semibold, .wrap = true });
    for (poll.answers, 0..) |answer, index| {
        ui.key(c, c.print("answer:{d}", .{index}));
        if (viewAnswer(c, sys, poll, answer, is_open)) if (Client.choose(c.alloc(), poll, answer.id) catch null) |selections| {
            actions.?.vote(m, selections);
            c.changed = true;
        };
    }
    const total: Text = if (poll.voters == 0) sys.t("No votes yet") else sys.count(c, poll.voters, "1 vote", "{d} votes");
    const foot = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
    defer foot.end();
    if (poll.ended) {
        ui.text(c, if (poll.voters == 0) sys.t("Poll ended without votes") else sys.fmt(c, "Poll ended · {s} · Winner: {s}", .{ total, poll.result(c.alloc()) catch "" }), .{ .size = sys.size(.label), .weight = .medium, .color = tk.on_surface_variant, .wrap = true });
        return;
    }
    ui.text(c, if (poll.hasVoted()) sys.fmt(c, "{s} · You voted", .{total}) else total, .{ .size = sys.size(.label), .color = tk.on_surface_variant });
    if (!is_open) return;
    const is_mine = std.mem.eql(u8, m.sender, env.?.me);
    if (is_mine and ui.button(c, sys.t("Edit poll"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) actions.?.ask(.edit_poll, m);
    if ((is_mine or env.?.can_redact_others) and ui.button(c, sys.t("End poll"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) actions.?.ask(.end_poll, m);
}

/// True once it is chosen or taken back.
fn viewAnswer(c: *ui.Context, sys: design.System, poll: Client.Poll, answer: Client.Answer, is_open: bool) bool {
    const tk = sys.tokens;
    const is_best = poll.ended and poll.leads(answer);
    var row = ui.div(c).column().wFull().px(10).py(7).gap(5).rounded(sys.radius_sm).bg(if (answer.mine) tk.surface_highest else tk.surface)
        .border(if (answer.mine or is_best) tk.outline else tk.outline_variant).borderW(1);
    if (is_open) row = row.hover(tk.surface_highest).control();
    defer row.end();
    const share: Text = if (poll.showsVotes()) c.print("{s}, {d}%", .{ sys.count(c, answer.votes, "1 vote", "{d} votes"), poll.percent(answer) }) else "";
    ui.access.describe(c, row.index, .{
        .role = if (poll.max_selections > 1) .checkbox else .radio_button,
        .label = if (share.len > 0) c.print("{s}, {s}", .{ answer.text, share }) else answer.text,
        .selected = answer.mine,
        .enabled = is_open,
    });
    {
        const line = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer line.end();
        const mark = ui.div(c).size(14, 14).rounded(if (poll.max_selections > 1) 3 else 7).border(if (answer.mine) sys.theme.text else tk.on_surface_variant).borderW(1).center();
        if (answer.mine) ui.div(c).size(8, 8).rounded(if (poll.max_selections > 1) 2 else 4).bg(sys.theme.text).end();
        mark.end();
        const words = ui.div(c).column().grow().minW(0);
        ui.text(c, answer.text, .{ .size = sys.size(.body), .weight = if (is_best) .semibold else .regular, .wrap = true });
        words.end();
        if (poll.showsVotes()) ui.text(c, c.print("{d}% · {d}", .{ poll.percent(answer), answer.votes }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    }
    if (poll.showsVotes()) {
        ui.key(c, "bar");
        const track = ui.div(c).row().wFull().h(4).rounded(2).bg(tk.outline_variant);
        defer track.end();
        // As wide as the last frame made it.
        const w = if (c.rects.get(c.node(track.index).id)) |rect| rect.w else w: {
            c.frameIn(0);
            break :w 0;
        };
        ui.div(c).w(w * @as(f32, @floatFromInt(poll.percent(answer))) / 100).h(4).rounded(2).bg(if (answer.mine or is_best) sys.theme.text else tk.on_surface_variant).end();
    }
    return is_open and c.interact(row.index, .{ .focusable = true }).clicked;
}
