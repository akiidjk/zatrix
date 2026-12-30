const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const MessageActions = @import("MessageActions.zig");
const Avatars = @import("Avatars.zig");
const ContextMenu = @import("ContextMenu.zig");
const MessageText = @import("MessageText.zig");
const Locations = @import("Locations.zig");
const Polls = @import("Polls.zig");
const Playback = @import("Playback.zig");
const LinkPreviews = @import("LinkPreviews.zig");
const Markdown = @import("../client/Markdown.zig");
const MediaContent = @import("matrix").media_events.MediaContent;
const Workspace = @import("../Workspace.zig");
const ThreadView = @This();

pub const Reply = struct {
    sender: []const u8,
    /// What to call the sender, if not that.
    label: ?[]const u8 = null,
    initials: []const u8,
    time: []const u8,
    body: []const u8,
    edited: bool = false,
    redacted: bool = false,
    /// For a line like "* Alice waves".
    name: []const u8 = "",
    msgtype: ?[]const u8 = null,
    literal: bool = false,
    rich: []const Markdown.Block = &.{},
    spoilers: MessageText.Spoilers = .{},
    card: ?struct { message: Inbox.Message, actions: ?*MessageActions } = null,
};

/// What a signed-in thread panel can do.
pub const Live = struct {
    actions: *MessageActions,
    playback: *Playback,
    previews: *LinkPreviews,
    /// Whether the room is encrypted.
    encrypted: bool = false,
    /// Composer text of the open thread.
    draft: ?*ui.TextBuffer = null,
    draft_key: []const u8 = "",
};

pub const Action = union(enum) {
    none,
    select_thread: []const u8,
    back_to_list,
    save: MediaContent,
};

draft: ui.TextBuffer = .{},
local_replies: std.ArrayList([]u8) = .empty,

pub const sample_root: Reply = .{
    .sender = "Morgan",
    .initials = "ER",
    .time = "14:08",
    .body = "The new plan is in the design room. Have a look when you can.",
};

pub const sample_replies = [_]Reply{
    .{ .sender = "Sam", .initials = "MV", .time = "14:12", .body = "Does it cover the theme settings too?" },
    .{ .sender = "Morgan", .initials = "ER", .time = "14:14", .body = "Yes, colors and spacing are in." },
    .{ .sender = "Kim", .initials = "ST", .time = "14:17", .body = "I tried it in a small window too. Works." },
};

pub fn deinit(self: *ThreadView, allocator: std.mem.Allocator) void {
    for (self.local_replies.items) |msg| allocator.free(msg);
    self.local_replies.deinit(allocator);
    self.draft.deinit();
}

pub fn reset(self: *ThreadView, allocator: std.mem.Allocator) void {
    for (self.local_replies.items) |msg| allocator.free(msg);
    self.local_replies.clearRetainingCapacity();
    self.draft.set("");
}

/// Renders the contextual Thread View panel.
pub fn view(
    self: *ThreadView,
    c: *ui.Context,
    sys: design.System,
    allocator: std.mem.Allocator,
    room_title: []const u8,
    current_user: []const u8,
    read_only: bool,
    is_preview: bool,
    live_messages: []const Inbox.Message,
    active_root_id: ?[]const u8,
    live: ?Live,
) Action {
    const tk = sys.tokens;

    const wrap = ui.div(c).column().wFull().grow().bg(tk.surface_low);
    defer wrap.end();

    if (!is_preview) {
        return viewLive(c, sys, room_title, live_messages, active_root_id, live);
    }

    {
        const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
        design.icon(c, .forum, 14, tk.on_surface_variant);
        ui.text(c, sys.fmt(c, "Thread in {s}", .{room_title}), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    {
        const root_box = ui.div(c).column().wFull().p(12).gap(6).bg(tk.surface);
        _ = renderReplyRow(c, sys, sample_root, null);
        root_box.end();
    }
    design.hLine(c, tk.outline_variant);

    {
        ui.key(c, "thread-replies");
        const stream = ui.div(c).column().wFull().grow().scrollY().p(12).gap(12);
        ui.text(c, sys.count(c, sample_replies.len + self.local_replies.items.len, "1 reply", "{d} replies"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
        for (sample_replies) |rep| {
            _ = renderReplyRow(c, sys, rep, null);
        }
        for (self.local_replies.items, 0..) |body, i| {
            ui.key(c, c.print("local-reply:{d}", .{i}));
            _ = renderReplyRow(c, sys, .{
                .sender = current_user,
                .initials = "YO",
                .time = sys.t("Now"),
                .body = body,
            }, null);
        }
        stream.end();
    }

    design.hLine(c, tk.outline_variant);

    // Thread reply composer (preview only)
    {
        const comp = ui.div(c).column().wFull().p(10).gap(6).bg(tk.surface);
        if (read_only) {
            ui.text(c, sys.t("You cannot reply here."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        } else {
            const box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            const submitted = design.composer(c, sys, &self.draft, sys.t("Reply in thread…"), sys.size(.label)).submitted;
            const foot = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, sys.t("In thread (preview)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
            const clicked = ui.button(c, sys.t("Reply"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true }).clicked;
            foot.end();
            box.end();
            if (submitted or clicked) {
                const txt = std.mem.trim(u8, self.draft.text(), " \t\r\n");
                if (txt.len > 0) {
                    if (allocator.dupe(u8, txt)) |copy| {
                        self.local_replies.append(allocator, copy) catch allocator.free(copy);
                        self.draft.set("");
                        c.changed = true;
                    } else |_| {}
                }
            }
        }
        comp.end();
    }
    return .none;
}

fn viewLive(
    c: *ui.Context,
    sys: design.System,
    room_title: []const u8,
    messages: []const Inbox.Message,
    active_root_id: ?[]const u8,
    live: ?Live,
) Action {
    const tk = sys.tokens;
    var action: Action = .none;

    if (active_root_id) |root_id| {
        const actions: ?*MessageActions = if (live) |l| l.actions else null;
        if (actions) |a| a.env.?.panel_root = root_id;
        defer if (actions) |a| {
            a.env.?.panel_root = null;
        };
        {
            const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
            if (ui.button(c, sys.t("All threads"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                action = .back_to_list;
            }
            ui.text(c, sys.fmt(c, "Thread in {s}", .{room_title}), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
            hdr.end();
        }
        design.hLine(c, tk.outline_variant);

        // Root message card
        {
            const root_box = ui.div(c).column().wFull().p(12).gap(6).bg(tk.surface);
            var root_msg: ?Inbox.Message = null;
            for (messages) |m| {
                if (m.event_id) |eid| {
                    if (std.mem.eql(u8, eid, root_id)) {
                        root_msg = m;
                        break;
                    }
                }
            }
            if (root_msg) |rm| {
                ui.key(c, "thread-root");
                if (renderLiveMessage(c, sys, rm, live, null)) action = .{ .save = rm.media.? };
            } else {
                ui.text(c, root_id, .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
                ui.text(c, sys.t("The first message of this thread is not loaded."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
            }
            root_box.end();
        }
        design.hLine(c, tk.outline_variant);

        // Replies stream
        {
            var reply_count: usize = 0;
            for (messages) |m| {
                if (m.thread_root_id) |rid| {
                    if (std.mem.eql(u8, rid, root_id)) reply_count += 1;
                }
            }
            ui.key(c, c.print("live-thread:{s}", .{root_id}));
            const stream = ui.div(c).column().wFull().grow().scrollY().p(12).gap(12);
            ui.text(c, sys.count(c, reply_count, "1 reply", "{d} replies"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            if (reply_count == 0) {
                ui.text(c, sys.t("No replies loaded."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
            } else {
                for (messages, 0..) |m, idx| {
                    const rid = m.thread_root_id orelse continue;
                    if (!std.mem.eql(u8, rid, root_id)) continue;
                    ui.key(c, c.print("tmsg:{d}", .{idx}));
                    if (renderLiveMessage(c, sys, m, live, if (c.rects.get(c.node(stream.index).id)) |r| r.y else null)) action = .{ .save = m.media.? };
                }
            }
            stream.end();
        }

        design.hLine(c, tk.outline_variant);
        if (live) |l| if (l.draft) |draft| l.actions.threadComposer(c, sys, draft, l.draft_key);
        return action;
    }

    // Thread list view
    {
        const hdr = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8).bg(tk.surface_low);
        design.icon(c, .forum, 14, tk.on_surface_variant);
        ui.text(c, sys.fmt(c, "Threads in {s}", .{room_title}), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    var thread_roots: usize = 0;
    for (messages) |m| {
        if (m.thread_reply_count > 0) thread_roots += 1;
    }

    if (thread_roots == 0) {
        // Also check for orphan thread replies whose root is older than loaded history.
        var orphan_root: ?[]const u8 = null;
        for (messages) |m| {
            if (m.thread_root_id) |rid| {
                orphan_root = rid;
                break;
            }
        }
        if (orphan_root) |rid| {
            const list = ui.div(c).column().wFull().grow().scrollY().p(12).gap(8);
            const card = design.sectionCard(c, sys);
            ui.text(c, sys.t("Thread of an older message"), .{ .size = sys.size(.label), .weight = .semibold });
            ui.text(c, rid, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
            if (ui.button(c, sys.t("Open thread"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                action = .{ .select_thread = rid };
            }
            card.end();
            list.end();
            return action;
        }
        const empty = ui.div(c).column().wFull().grow().p(20).itemsCenter().justifyCenter().gap(8);
        design.icon(c, .forum, 22, tk.on_surface_variant);
        ui.text(c, sys.t("No threads yet"), .{ .size = sys.size(.message), .weight = .semibold });
        ui.text(c, sys.t("Threads of the loaded messages show here."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
        empty.end();
        return action;
    }

    ui.key(c, "live-thread-list");
    const list = ui.div(c).column().wFull().grow().scrollY().p(12).gap(8);
    for (messages, 0..) |m, idx| {
        if (m.thread_reply_count == 0) continue;
        const eid = m.event_id orelse continue;
        ui.key(c, c.print("troot:{d}", .{idx}));
        const card = design.sectionCard(c, sys);
        const top = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(6);
        ui.text(c, design.personName(c, if (live) |l| l.actions.env.?.members else &.{}, m.sender), .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, sys.chat.clock.time(c, m), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        top.end();
        ui.text(c, m.preview(c.alloc()), .{ .size = sys.size(.label), .color = if (m.redacted) tk.on_surface_variant else sys.theme.text, .wrap = true });
        const foot = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(6);
        design.statusChip(c, sys, sys.count(c, m.thread_reply_count, "1 reply", "{d} replies"), .neutral);
        if (ui.button(c, sys.t("Open thread"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
            action = .{ .select_thread = eid };
        }
        foot.end();
        card.end();
    }
    list.end();
    return action;
}

/// True if the user wants to save its file.
fn renderLiveMessage(c: *ui.Context, sys: design.System, m: Inbox.Message, live: ?Live, top: ?f32) bool {
    const actions: ?*MessageActions = if (live) |l| l.actions else null;
    var save = false;
    const tk = sys.tokens;
    const members: []const Inbox.RoomMember = if (actions) |a| if (a.env) |env| env.members else &.{} else &.{};
    const label = design.personName(c, members, m.sender);
    var col = ui.div(c).column().wFull().gap(4);
    if (actions) |a| if (a.env) |env| if (MessageActions.mentionsUser(env, m)) design.mentionMark(c, sys, &col);
    if (m.reply_to) |rep| {
        const q = ui.div(c).row().wFull().px(8).py(4).gap(6).rounded(sys.radius_sm).bg(tk.surface_lowest).border(tk.outline_variant).borderW(1);
        ui.text(c, if (rep.sender) |sender| design.personName(c, members, sender) else sys.t("Reply"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.text(c, rep.body orelse sys.t("Earlier message"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        q.end();
    }
    const user_hit = renderReplyRow(c, sys, .{
        .sender = m.sender,
        .label = label,
        .initials = Workspace.initial(label),
        .time = switch (m.delivery) {
            .synced => sys.chat.clock.time(c, m),
            .pending => sys.t("Sending…"),
            .queued_offline => sys.t("Queued offline"),
            .sent => sys.t("Sent"),
            // Under the message, with what can be done.
            .failed => "",
        },
        .body = m.body,
        .edited = m.edited,
        .redacted = m.redacted,
        .name = Inbox.nameOf(members, m.sender) orelse design.localpart(m.sender),
        .msgtype = m.msgtype,
        .literal = m.literal,
        .rich = m.rich,
        .spoilers = .{ .segments = m.segments, .message = m.event_id orelse m.transaction_id orelse "", .revealed = if (actions) |a| &a.revealed else null },
        .card = if (m.poll != null or m.location != null) .{ .message = m, .actions = actions } else null,
    }, if (actions) |a| (if (a.env) |env| env.avatars else null) else null);
    if (live) |l| l.previews.view(c, sys, m, l.encrypted);
    if (live) |l| if (l.playback.canPlay(m)) {
        save = l.playback.view(c, sys, m);
    };
    if (actions) |a| {
        if (user_hit) |at| {
            a.showUser(m.sender, at.menu);
            // The owner has already looked in this frame.
            c.changed = true;
        }
        if (m.delivery == .failed) _ = a.failedMessage(c, sys, m, false);
        a.pills(c, sys, m);
        a.trigger(c, sys, m);
        a.hover(c, sys, col, m, top);
    }
    col.end();
    return save;
}

/// Set when the avatar or name was pressed, or asked for its menu.
fn renderReplyRow(c: *ui.Context, sys: design.System, rep: Reply, avatars: ?*Avatars) ?struct { menu: ?ui.Rect } {
    var hit = false;
    var menu: ?ui.Rect = null;
    const tk = sys.tokens;
    const row = ui.div(c).row().wFull().gap(8);
    if (sys.chat.avatars) {
        const av = ui.div(c).size(26, 26).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center().control();
        hit = c.interact(av.index, .{}).clicked;
        ui.access.hide(c, av.index);
        if (avatars) |a| a.view(c, av, rep.sender, rep.initials, 26, sys.radius, 10) else ui.text(c, rep.initials, .{ .size = 10, .weight = .bold });
        av.end();
        menu = ContextMenu.asked(c, av);
    }
    {
        const col = ui.div(c).column().grow();
        const meta = ui.div(c).row().wFull().itemsCenter().gap(6);
        const sender = ui.div(c).row().h(design.space.target_min).itemsCenter().control();
        if (c.interact(sender.index, .{ .focusable = true }).clicked) hit = true;
        c.addA11y(sender.index, .button, rep.label orelse rep.sender, "", false, true);
        ui.text(c, rep.label orelse rep.sender, .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
        sender.end();
        menu = ContextMenu.asked(c, sender) orelse menu;
        if (rep.time.len > 0) ui.text(c, rep.time, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        if (rep.edited) {
            ui.text(c, sys.t("(edited)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        }
        meta.end();
        if (rep.redacted)
            ui.text(c, rep.body, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true })
        else if (rep.card) |card| {
            if (card.message.poll) |poll| Polls.card(c, sys, card.message, poll, card.actions) else Locations.card(c, sys, card.message, card.message.location.?, card.actions);
        } else MessageText.message(c, sys, .{ .body = rep.body, .name = rep.name, .msgtype = rep.msgtype, .literal = rep.literal, .rich = rep.rich, .spoilers = rep.spoilers }, .{ .size = sys.size(.label), .color = sys.theme.text }, 2);
        col.end();
    }
    row.end();
    return if (hit or menu != null) .{ .menu = menu } else null;
}
