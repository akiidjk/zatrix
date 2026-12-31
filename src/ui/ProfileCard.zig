//! The card of the signed-in user, over their name below the room list: who they are, what others see
//! of them, and the ways on from there.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const Presence = @import("Presence.zig");
const Profile = @import("Profile.zig");
const ProfileCard = @This();
const Text = []const u8;

/// Where it is open.
at: ?ui.Rect = null,
/// What had the keyboard before.
focus: u64 = 0,
/// Panel node ID from the last frame so the popover sits flush above `at`.
panel_id: u64 = 0,

pub const Choice = enum { edit, switch_account, feedback, sign_out };

pub const Env = struct {
    worker: *Inbox.Worker,
    profile: *Profile,
    presence: *Presence,
    avatars: *Avatars,
    user_id: Text,
    /// What the dock says.
    status: Text,
    /// There is a server.
    is_live: bool,
    has_accounts: bool,
};

const width = 300;
const banner_h = 56;
const picture = 72;
const row_h = 34;

/// Opens it at the button that was just used.
pub fn open(self: *ProfileCard, c: *ui.Context) void {
    self.* = .{ .at = c.rects.get(c.focus) orelse .{ .x = c.input.mouse.x, .y = c.input.mouse.y }, .focus = c.focus };
    // Its keys are not for the composer.
    c.focus = 0;
    c.changed = true;
}

pub fn close(self: *ProfileCard, c: *ui.Context) void {
    if (self.at == null) return;
    c.focus = self.focus;
    self.* = .{};
    c.changed = true;
}

/// What the user chose, which also closes it. A status or a copy leaves it open.
pub fn view(self: *ProfileCard, c: *ui.Context, sys: design.System, env: Env) ?Choice {
    const at = self.at orelse return null;
    const tk = sys.tokens;
    if (env.is_live) env.profile.load(env.worker);
    const known = if (env.profile.known) |action| action.outcome.?.profile else null;
    const name = design.clip(if (known) |profile| profile.display_name orelse design.localpart(env.user_id) else design.localpart(env.user_id));
    const entry = if (env.is_live) env.presence.own(env.worker, env.user_id) else null;

    const rows: f32 = 3 + @as(f32, if (env.is_live) 4 else 0) + @as(f32, if (env.has_accounts) 1 else 0);
    const est_h = banner_h + 106 + rows * row_h + @as(f32, if (env.is_live) 10 else 6);
    const measured = if (self.panel_id != 0) c.rects.get(self.panel_id) else null;
    if (measured == null) c.frameIn(0);
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const pop = design.popover(c, sys, "profile-card", at, @min(width, c.size.w - 16), if (measured) |r| r.h else est_h);
    self.panel_id = pop.panel.id();
    defer pop.end();
    {
        const banner = ui.div(c).wFull().h(banner_h).bg(sys.theme.accent);
        defer banner.end();
        // Half over the edge of the banner.
        const frame = ui.div(c).absolute().offset(14, banner_h - picture / 2).size(picture, picture).roundedFull().bg(tk.surface_low).center();
        defer frame.end();
        const inner = ui.div(c).size(picture - 8, picture - 8).roundedFull().bg(tk.surface_high).center();
        if (!env.avatars.picture(c, inner, if (known) |profile| profile.avatar_url else null, picture - 8, (picture - 8) / 2))
            ui.text(c, @import("../Workspace.zig").initial(name), .{ .size = 24, .weight = .bold });
        if (entry) |own| Presence.mark(c, sys, own.presence, picture - 10);
        inner.end();
    }
    {
        const about = ui.div(c).column().wFull().px(16).pt(picture / 2 + 8).pb(10).gap(2);
        defer about.end();
        ui.text(c, name, .{ .size = sys.size(.title), .weight = .bold, .truncate = .ellipsis });
        ui.text(c, design.clip(env.user_id), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
        if (entry) |own| Presence.line(c, sys, own, .label) else ui.text(c, env.status, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
    }
    var chosen: ?Choice = null;
    const list = ui.div(c).column().wFull().px(6).pb(6);
    defer list.end();
    if (env.is_live) {
        design.hLine(c, tk.outline_variant);
        const now = env.presence.wanted orelse env.worker.sync_presence orelse .online;
        for ([_]Presence.State{ .online, .unavailable, .offline }) |state| {
            if (row(c, sys, Presence.choiceLabel(sys, state), .{ .state = state }, state == now, false) and state != now) env.presence.choose(c, env.worker, env.user_id, state);
        }
        design.hLine(c, tk.outline_variant);
    }
    if (row(c, sys, sys.t("Edit profile"), .{ .icon = .edit }, false, false)) chosen = .edit;
    if (row(c, sys, sys.t("Copy ID"), .{ .icon = .copy }, false, false)) c.clipboard.write(c.clipboard.ctx, env.user_id);
    if (env.has_accounts and row(c, sys, sys.t("Switch account"), .{ .icon = .users }, false, false)) chosen = .switch_account;
    if (row(c, sys, sys.t("Report a bug & Feedback"), .{ .icon = .bug }, false, false)) chosen = .feedback;
    if (env.is_live and row(c, sys, sys.t("Sign out"), .{ .icon = .log_out }, false, true)) chosen = .sign_out;
    if (chosen != null or pop.beside) self.close(c);
    return chosen;
}

const Mark = union(enum) { icon: design.Icon, state: Presence.State };

fn row(c: *ui.Context, sys: design.System, label: Text, mark: Mark, is_current: bool, danger: bool) bool {
    const tk = sys.tokens;
    const color = if (danger) tk.@"error" else sys.theme.text;
    ui.key(c, label);
    const box = ui.div(c).row().wFull().h(row_h).px(10).gap(10).itemsCenter().rounded(sys.radius_sm).hover(if (danger) tk.error_container else tk.surface_highest).control();
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = is_current });
    const slot = ui.div(c).size(16, 16).center();
    switch (mark) {
        .icon => |kind| design.icon(c, kind, 16, if (danger) color else tk.on_surface_variant),
        .state => |state| Presence.dot(c, sys, state, 10),
    }
    slot.end();
    const words = ui.div(c).row().grow().minW(0);
    ui.text(c, label, .{ .size = sys.size(.body), .weight = .medium, .color = color, .truncate = .ellipsis });
    words.end();
    if (is_current) design.icon(c, .check_circle, 16, sys.theme.accent);
    const hit = c.interact(box.index, .{ .focusable = true });
    if (hit.clicked) c.changed = true;
    return hit.clicked;
}
