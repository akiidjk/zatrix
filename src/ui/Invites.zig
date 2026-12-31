//! The invites section of the room list, and what the user already answered. Names and IDs come
//! from strangers: they are only drawn as text, cut to a bounded single line.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const Workspace = @import("../Workspace.zig");
const Invites = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

answers: std.ArrayList(Answer) = .empty,

const Answer = struct {
    room_id: []u8,
    action_id: u64,
    accept: bool,
    /// Null while the request is pending or done. Both keep the buttons disabled.
    failure: ?Inbox.Action.Failure.Kind = null,
};

pub const Choice = struct { room_id: Text, accept: bool };

pub const Event = union(enum) {
    answer: Choice,
    /// The page of the invite.
    show: Text,
};

pub const State = union(enum) { open, pending, failed: Inbox.Action.Failure.Kind };

/// What came of the answer to an invite.
pub fn stateOf(self: *Invites, room_id: Text) State {
    const answer = self.find(room_id) orelse return .open;
    return if (answer.failure) |kind| .{ .failed = kind } else .pending;
}

pub fn deinit(self: *Invites) void {
    for (self.answers.items) |a| gpa.free(a.room_id);
    self.answers.deinit(gpa);
}

fn find(self: *Invites, room_id: Text) ?*Answer {
    for (self.answers.items) |*a| if (std.mem.eql(u8, a.room_id, room_id)) return a;
    return null;
}

/// Remembers the request of a choice. A null `action_id` means the worker refused it.
pub fn answered(self: *Invites, choice: Choice, action_id: ?u64) void {
    const answer = self.find(choice.room_id) orelse blk: {
        const id = gpa.dupe(u8, choice.room_id) catch return;
        self.answers.append(gpa, .{ .room_id = id, .action_id = 0, .accept = false }) catch return gpa.free(id);
        break :blk &self.answers.items[self.answers.items.len - 1];
    };
    answer.action_id = action_id orelse 0;
    answer.accept = choice.accept;
    answer.failure = if (action_id == null) .internal else null;
}

/// Returns false if the action did not come from an invite.
pub fn complete(self: *Invites, action_id: u64, outcome: Inbox.Action.Outcome) bool {
    for (self.answers.items) |*a| {
        if (a.action_id != action_id) continue;
        if (outcome == .failed) a.failure = outcome.failed.kind;
        return true;
    }
    return false;
}

/// Forgets answers whose invite is gone. Returns the ID of an accepted room or Space that sync
/// delivered, which the caller frees.
pub fn settle(self: *Invites, invites: []const Inbox.Invite, rooms: []const Inbox.Room, spaces: []const Inbox.Space) ?[]u8 {
    var index: usize = 0;
    next: while (index < self.answers.items.len) {
        const answer = self.answers.items[index];
        for (invites) |invite| if (std.mem.eql(u8, invite.room_id, answer.room_id)) {
            index += 1;
            continue :next;
        };
        _ = self.answers.orderedRemove(index);
        if (answer.accept) {
            for (rooms) |room| if (std.mem.eql(u8, room.id, answer.room_id)) return answer.room_id;
            for (spaces) |space| if (std.mem.eql(u8, space.id, answer.room_id)) return answer.room_id;
        }
        gpa.free(answer.room_id);
    }
    return null;
}

/// A human-readable headline for an invite, never a raw Matrix room ID.
pub fn displayTitle(invite: Inbox.Invite, sys: design.System) Text {
    if (invite.title.len > 0 and !std.mem.startsWith(u8, invite.title, "!")) return design.clip(invite.title);
    if (invite.is_direct) {
        if (invite.inviter) |by| {
            const name = inviterName(invite, by);
            if (name.len > 0) return name;
        }
        return sys.t("Direct message");
    }
    return if (invite.is_space) sys.t("Unnamed Space") else sys.t("Unnamed room");
}

/// The page of the invite has the ID too.
fn inviterName(invite: Inbox.Invite, user_id: Text) Text {
    const name = design.clip(std.mem.trim(u8, invite.inviter_name orelse "", " \t\r\n"));
    return if (name.len > 0 and name[0] != '@') name else design.clip(design.localpart(user_id));
}

/// The invites as a list. Where the rail shows those to Spaces, `.rooms` leaves them out.
pub fn view(self: *Invites, c: *ui.Context, sys: design.System, invites: []const Inbox.Invite, avatars: *Avatars, which: enum { all, rooms }) ?Event {
    const tk = sys.tokens;
    var event: ?Event = null;
    var is_first = true;
    for (invites) |invite| {
        if (which == .rooms and invite.is_space) continue;
        if (is_first) {
            const hdr = ui.div(c).row().wFull().px(6).pt(4).pb(2).itemsCenter();
            ui.text(c, sys.t("Invites"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            hdr.end();
        }
        is_first = false;
        const state = self.stateOf(invite.room_id);
        const heading = displayTitle(invite, sys);
        ui.key(c, c.print("invite:{s}", .{invite.room_id}));
        const card = ui.div(c).column().wFull().p(10).gap(8).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
        defer card.end();
        {
            const about = ui.div(c).row().wFull().gap(10).itemsCenter().p(2).rounded(sys.radius_sm).hover(tk.surface_high).control();
            defer about.end();
            ui.access.describe(c, about.index, .{ .role = .button, .label = sys.fmt(c, "Show the invite to {s}", .{heading}) });
            if (c.interact(about.index, .{ .focusable = true }).clicked) event = .{ .show = invite.room_id };
            const is_person = invite.is_direct and invite.avatar_url == null;
            const avatar_url = if (is_person) invite.inviter_avatar else invite.avatar_url;
            const radius: f32 = if (is_person) 18 else sys.radius;
            const tile = ui.div(c).size(36, 36).rounded(radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
            if (!avatars.picture(c, tile, avatar_url, 36, radius)) {
                ui.text(c, if (is_person) Workspace.initial(heading) else Workspace.monogram(c, heading), .{ .size = 13, .weight = .bold });
            }
            tile.end();
            const words = ui.div(c).column().grow().minW(0).gap(2);
            defer words.end();
            ui.text(c, heading, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
            {
                const meta = ui.div(c).row().wFull().itemsCenter().gap(4);
                defer meta.end();
                const kind_icon: design.Icon = if (invite.is_space) .spaces else if (invite.is_direct) .forum else .tag;
                const kind_label = if (invite.is_space) sys.t("Space") else if (invite.is_direct) sys.t("Direct message") else sys.t("Room");
                design.icon(c, kind_icon, 11, tk.on_surface_variant);
                ui.text(c, kind_label, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                if (invite.encrypted) design.icon(c, .lock, 11, tk.on_surface_variant);
            }
            const by = if (invite.inviter) |id| inviterName(invite, id) else sys.t("Unknown inviter");
            if (!std.mem.eql(u8, by, heading)) ui.text(c, by, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        }
        if (state == .failed) ui.text(c, sys.fmt(c, "Action failed: {s}", .{sys.tr(state.failed.text())}), .{ .size = sys.size(.caption), .color = tk.info, .wrap = true });
        const buttons = ui.div(c).row().wFull().gap(6);
        defer buttons.end();
        const free = state != .pending;
        if (cardButton(c, sys, "accept", .check_circle, sys.t("Accept"), true, free)) {
            event = .{ .answer = .{ .room_id = invite.room_id, .accept = true } };
        }
        if (cardButton(c, sys, "decline", .close, sys.t("Decline"), false, free)) {
            event = .{ .answer = .{ .room_id = invite.room_id, .accept = false } };
        }
    }
    return event;
}

fn cardButton(c: *ui.Context, sys: design.System, key: Text, icon: design.Icon, label: Text, primary: bool, enabled: bool) bool {
    const tk = sys.tokens;
    const bg = if (primary) sys.theme.accent else tk.surface;
    const fg = if (primary) sys.theme.accent_text else sys.theme.text;
    ui.key(c, key);
    var box = ui.div(c).row().grow().minW(0).h(30).px(8).center().gap(5).rounded(sys.radius).bg(bg).hover(bg.mix(fg, 0.12)).control();
    if (!primary) box = box.border(tk.outline_variant).borderW(1);
    if (!enabled) box = box.opacity(0.45);
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .enabled = enabled });
    design.icon(c, icon, 13, fg);
    ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium, .color = fg, .truncate = .ellipsis });
    box.end();
    const it = c.interact(box.index, .{ .focusable = enabled });
    if (!it.clicked or !enabled) return false;
    c.changed = true;
    return true;
}

pub const PageAction = union(enum) { none, back, accept, decline };

/// The page of one invite: who asks, and what they invite to. All of it is text of a stranger.
pub fn page(self: *Invites, c: *ui.Context, sys: design.System, invite: Inbox.Invite, avatars: *Avatars) PageAction {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    const state = self.stateOf(invite.room_id);
    const heading = displayTitle(invite, sys);
    var action: PageAction = .none;
    const root = ui.div(c).column().w(0).grow().hFull().bg(sys.theme.background);
    defer root.end();
    {
        const header = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        defer header.end();
        if (design.backButton(c, sys, "invite-back", compact, sys.t("Back to timeline"))) action = .back;
        design.icon(c, .mail, 16, tk.on_surface_variant);
        ui.text(c, sys.t("Invite"), .{ .size = sys.size(.message), .weight = .semibold });
    }
    design.hLine(c, tk.outline_variant);

    ui.key(c, invite.room_id);
    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 16 else 32).itemsCenter().justifyCenter();
    defer scroll.end();
    const card = ui.div(c).column().wFull().maxW(440).p(if (compact) 20 else 32).gap(20).itemsCenter().rounded(sys.radius_md).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    defer card.end();
    {
        const row = ui.div(c).row().wFull().gap(12).itemsCenter().justifyCenter();
        defer row.end();
        const by = invite.inviter orelse "";
        const name = inviterName(invite, by);
        const face = ui.div(c).size(36, 36).roundedFull().bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        if (!avatars.picture(c, face, invite.inviter_avatar, 36, 18)) ui.text(c, Workspace.initial(name), .{ .size = 13, .weight = .bold });
        face.end();
        const words = ui.div(c).column().gap(2).minW(0).maxW(300);
        defer words.end();
        ui.text(c, if (name.len > 0) sys.fmt(c, "{s} invites you", .{name}) else sys.t("You are invited"), .{ .size = sys.size(.message), .weight = .semibold, .wrap = true });
        // Names can be faked. The ID cannot.
        ui.text(c, if (by.len > 0) design.clip(by) else sys.t("Unknown inviter"), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    }
    {
        const is_person = invite.is_direct and invite.avatar_url == null;
        const avatar_url = if (is_person) invite.inviter_avatar else invite.avatar_url;
        const radius: f32 = if (is_person) 40 else 20;
        const tile = ui.div(c).size(80, 80).rounded(radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        defer tile.end();
        if (!avatars.picture(c, tile, avatar_url, 80, radius)) ui.text(c, if (is_person) Workspace.initial(heading) else Workspace.monogram(c, heading), .{ .size = 28, .weight = .bold });
    }
    {
        const about = ui.div(c).column().wFull().gap(8).itemsCenter();
        defer about.end();
        ui.text(c, heading, .{ .size = sys.size(.heading), .weight = .bold, .wrap = true, .max_lines = 3, .text_align = .center });
        const kind = if (invite.is_space)
            if (invite.is_public) |public| if (public) sys.t("Public Space") else sys.t("Private Space") else sys.t("Space")
        else if (invite.is_direct)
            sys.t("Direct message")
        else if (invite.is_public) |public| if (public) sys.t("Public room") else sys.t("Private room") else sys.t("Room");
        ui.text(c, if (invite.member_count > 0) c.print("{s} · {s}", .{ kind, sys.count(c, invite.member_count, "1 member", "{d} members") }) else kind, .{ .size = sys.size(.body), .color = tk.on_surface_variant });
        if (invite.topic.len > 0) ui.text(c, design.clipTo(invite.topic, 500), .{ .size = sys.size(.body), .color = tk.on_surface_variant, .wrap = true, .max_lines = 6, .text_align = .center });
    }
    if (state == .failed) ui.text(c, sys.fmt(c, "Action failed: {s}", .{sys.tr(state.failed.text())}), .{ .size = sys.size(.label), .color = tk.info, .wrap = true });
    const row = ui.div(c).row().wFull().gap(12);
    defer row.end();
    const free = state != .pending;
    if (design.actionButton(c, sys, "invite-decline", .close, sys.t("Decline"), .{ .grow = true, .enabled = free })) action = .decline;
    if (design.actionButton(c, sys, "invite-accept", .check_circle, sys.t("Accept"), .{ .style = .primary, .grow = true, .enabled = free })) action = .accept;
    return action;
}
