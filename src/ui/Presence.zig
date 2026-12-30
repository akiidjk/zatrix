//! Shows who is online, and in the settings lets the user choose what others see of them.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const i18n = @import("../i18n.zig");
const Inbox = @import("../Inbox.zig");
const Presence = @This();
const Entry = Inbox.Presence.Entry;
pub const State = Inbox.Presence.State;
const Text = []const u8;
const gpa = std.heap.c_allocator;
const max_message = Inbox.Presence.max_message;

/// The own status message, as typed.
message: ui.TextBuffer = .{},
/// Hash of the saved message that `message` was last set to.
saved: u64 = std.hash.Wyhash.hash(0, ""),
running: ?u64 = null,
/// What the running request sets, which shows at once.
wanted: ?State = null,
/// Why the last change failed.
failure: ?Inbox.Action.Failure.Kind = null,
/// Hashes of the users that the server was asked about, once in a session.
asked: std.AutoHashMapUnmanaged(u64, void) = .empty,

pub fn deinit(self: *Presence) void {
    self.message.deinit();
    self.asked.deinit(gpa);
    self.* = .{};
}

/// A sync only tells what changed, so the server is asked about the user and the `shown` others.
pub fn poll(self: *Presence, worker: *Inbox.Worker, me: Text, shown: []const ?Text) void {
    if (!worker.ready or worker.offline) return;
    // First, as it tells whether the server has presence at all.
    self.ask(worker, me);
    for (shown) |other| if (other) |user| if (!Inbox.Ignored.has(worker.rooms.ignored, user)) self.ask(worker, user);
}

fn ask(self: *Presence, worker: *Inbox.Worker, user_id: Text) void {
    if (worker.presence.users.contains(user_id)) return;
    const seen = self.asked.getOrPut(gpa, std.hash.Wyhash.hash(0, user_id)) catch return;
    if (!seen.found_existing) _ = worker.submit(.{ .get_presence = .{ .user_id = user_id } });
}

/// True if the action was about presence. The worker keeps what the server said, and many servers
/// refuse to say anything, which is no news.
pub fn complete(self: *Presence, action: *const Inbox.Action) bool {
    if (action.request == .get_presence) return true;
    if (action.request != .set_presence) return false;
    if (self.running == action.id) {
        self.running = null;
        self.wanted = null;
        self.failure = if (action.outcome.? == .failed) action.outcome.?.failed.kind else null;
    }
    return true;
}

/// The own presence, as the user last chose it.
pub fn own(self: *const Presence, worker: *const Inbox.Worker, me: Text) ?Entry {
    var entry = worker.presenceOf(me) orelse return null;
    if (self.wanted) |state| {
        if (state != entry.presence) entry.currently_active = null;
        entry.presence = state;
    }
    return entry;
}

/// The other person of a direct chat between two.
pub fn partner(room: Inbox.Room) ?Text {
    return if (room.direct_left or room.joined_member_count > 2) null else room.direct_user;
}

pub fn label(entry: Entry) Text {
    return switch (entry.presence) {
        .online => if (entry.currently_active orelse false) i18n.mark("Active now") else i18n.mark("Online"),
        .unavailable => i18n.mark("Unavailable"),
        .offline => i18n.mark("Offline"),
    };
}

/// What the user wrote, on one line. Null for nothing.
pub fn messageOf(entry: Entry) ?Text {
    const text = design.clip(trimmed(entry.status_msg orelse return null));
    return if (text.len > 0) text else null;
}

/// The words for `entry` and the message, for one line.
pub fn words(c: *ui.Context, sys: design.System, entry: Entry) Text {
    const state = sys.tr(label(entry));
    return if (messageOf(entry)) |text| c.print("{s} · {s}", .{ state, text }) else state;
}

/// Differs in its shape too: full, full with a bar, and hollow. Whatever it is in has to say the state in words.
pub fn dot(c: *ui.Context, sys: design.System, state: State, size: f32) void {
    const tk = sys.tokens;
    var box = ui.div(c).size(size, size).roundedFull().center();
    box = switch (state) {
        .online => box.bg(tk.success),
        .unavailable => box.bg(tk.warning),
        .offline => box.border(tk.on_surface_variant).borderW(2),
    };
    if (state == .unavailable) ui.div(c).size(size * 0.6, 2).bg(tk.surface_lowest).end();
    box.end();
}

/// The dot in the corner of an open avatar box of `side`.
pub fn mark(c: *ui.Context, sys: design.System, state: State, side: f32) void {
    const box = ui.div(c).absolute().offset(side - 10, side - 10).size(12, 12).roundedFull().bg(sys.tokens.surface_lowest).center();
    dot(c, sys, state, 8);
    box.end();
}

/// The dot and the words, cut to one line.
pub fn line(c: *ui.Context, sys: design.System, entry: Entry, role: design.TextRole) void {
    ui.key(c, "presence-line");
    const said = words(c, sys, entry);
    const row = ui.div(c).row().wFull().minW(0).itemsCenter().gap(6).tooltip(said, .{});
    defer row.end();
    // The text itself may be cut.
    ui.access.describe(c, row.index, .{ .role = .static_text, .label = said });
    dot(c, sys, entry.presence, 8);
    const text = ui.div(c).row().grow().minW(0).clip();
    ui.text(c, said, .{ .size = sys.size(role), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    text.end();
}

pub fn choiceLabel(sys: design.System, state: State) Text {
    return switch (state) {
        .online => sys.t("Online"),
        .unavailable => sys.t("Unavailable"),
        .offline => sys.t("Appear offline"),
    };
}

fn submit(self: *Presence, c: *ui.Context, worker: *Inbox.Worker, state: State, message: ?Text) void {
    self.running = worker.submit(.{ .set_presence = .{ .presence = state, .status_msg = message } });
    self.failure = if (self.running == null) .storage else null;
    self.wanted = if (self.running == null) null else state;
    c.changed = true;
}

/// Keeps the status message.
pub fn choose(self: *Presence, c: *ui.Context, worker: *Inbox.Worker, me: Text, state: State) void {
    if (self.running != null or !worker.ready or worker.offline) return;
    self.submit(c, worker, state, if (self.own(worker, me)) |entry| entry.status_msg orelse "" else null);
}

/// The card in the settings.
pub fn view(self: *Presence, c: *ui.Context, sys: design.System, worker: *Inbox.Worker, me: Text) void {
    const tk = sys.tokens;
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, sys.t("Status"), .{ .size = sys.size(.message), .weight = .semibold });
    const known = self.own(worker, me);
    if (known) |entry| line(c, sys, entry, .label);
    const kept = if (known) |entry| entry.status_msg orelse "" else "";
    const hash = std.hash.Wyhash.hash(0, kept);
    if (known != null and hash != self.saved) {
        // What is being typed stays.
        if (std.hash.Wyhash.hash(0, trimmed(self.message.text())) == self.saved) self.message.set(kept);
        self.saved = hash;
    }

    const idle = self.running == null and worker.ready and !worker.offline;
    const chosen = self.wanted orelse worker.sync_presence orelse .online;
    {
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer row.end();
        for ([_]State{ .online, .unavailable, .offline }) |state| {
            const clicked = design.filterPill(c, c.print("presence:{t}", .{state}), choiceLabel(sys, state), state == chosen, sys);
            if (clicked and state != chosen) self.choose(c, worker, me, state);
        }
    }
    ui.text(c, sys.t("Status message"), .{ .size = sys.size(.label), .weight = .medium });
    const text = trimmed(self.message.text());
    const problem = problemOf(c, sys, text);
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const box = ui.div(c).w(0).grow().minW(0);
        const entered = ui.textField(c, &self.message, .{ .label = sys.t("Status message"), .placeholder = sys.t("What are you up to?"), .width = .fill, .size = sys.size(.body) }).submitted;
        box.end();
        const can_save = idle and problem == null and !std.mem.eql(u8, text, kept);
        const pressed = ui.button(c, sys.t("Save status"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !can_save }).clicked;
        if ((pressed or entered) and can_save) self.submit(c, worker, chosen, text);
        if (kept.len > 0 and ui.button(c, sys.t("Clear"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked and idle) {
            self.message.set("");
            self.saved = std.hash.Wyhash.hash(0, "");
            self.submit(c, worker, chosen, "");
        }
    }
    const is_wrong = problem != null or self.failure != null;
    const hint: Text = problem orelse if (self.failure) |kind| switch (kind) {
        .forbidden, .not_found => sys.t("Your homeserver does not let you set a status. It stays as it was."),
        else => sys.fmt(c, "Your status was not changed: {s}.", .{sys.tr(kind.text())}),
    } else if (worker.offline)
        sys.t("You are offline.")
    else if (self.running != null)
        sys.t("Working…")
    else if (!worker.has_presence)
        sys.t("Your homeserver does not seem to tell who is online, so others may not see this.")
    else if (chosen == .online)
        sys.t("People you share a room with can see it. It is never encrypted.")
    else
        sys.t("People you share a room with can see it. It is never encrypted. You are online again when you next start Zatrix.");
    ui.text(c, hint, .{ .size = sys.size(.caption), .color = if (is_wrong) tk.warning else tk.on_surface_variant, .wrap = true });
}

fn trimmed(text: Text) Text {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn problemOf(c: *ui.Context, sys: design.System, text: Text) ?Text {
    const length = std.unicode.utf8CountCodepoints(text) catch return sys.t("This text cannot be used.");
    if (length > max_message) return sys.fmt(c, "{d} characters are too many. At most {d} are allowed.", .{ length, max_message });
    for (text) |byte| if (std.ascii.isControl(byte)) return sys.t("Use one line only.");
    return null;
}
