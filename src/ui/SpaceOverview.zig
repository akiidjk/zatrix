const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const SpaceOverview = @This();

/// Preview-only directory entry for `--preview` mode.
pub const DirectoryRoom = struct {
    id: []const u8,
    name: []const u8,
    alias: []const u8,
    topic: []const u8,
    members: usize,
    is_private: bool = true,
    is_subspace: bool = false,
    joined: bool = false,
};

pub const SpaceInfo = struct {
    monogram: []const u8,
    name: []const u8,
    alias: []const u8,
    description: []const u8,
    members: usize,
    online: usize,
    room_count: usize,
};

pub const Action = union(enum) {
    none,
    open_room: []const u8,
    toggle_join: []const u8,
    join_room: []const u8,
    create_room: struct { name: []const u8, encrypted: bool },
    back_to_timeline,
};

filter: ui.TextBuffer = .{},
join_input: ui.TextBuffer = .{},
create_input: ui.TextBuffer = .{},
create_encrypted: bool = true,
joined_override: [sample_rooms.len]bool = .{ true, true, true, true, false, false },

pub const sample_space: SpaceInfo = .{
    .monogram = "ZC",
    .name = "Zatrix Core",
    .alias = "#core:zatrix.dev",
    .description = "Team workspace for Zatrix product design, desktop releases, and cross-functional collaboration.",
    .members = 48,
    .online = 19,
    .room_count = 6,
};

pub const sample_rooms = [_]DirectoryRoom{
    .{ .id = "design", .name = "Zatrix design", .alias = "#design-review:zatrix.dev", .topic = "UI refinements, component feedback, and layout critiques", .members = 29, .is_private = true, .joined = true },
    .{ .id = "dev", .name = "Engineering", .alias = "#engineering:zatrix.dev", .topic = "Encrypted desktop client engineering and architecture notes", .members = 14, .is_private = true, .joined = true },
    .{ .id = "general", .name = "General", .alias = "#general:zatrix.dev", .topic = "Team coordination, weekly milestones, and workspace updates", .members = 48, .is_private = true, .joined = true },
    .{ .id = "docs", .name = "Documentation", .alias = "#docs:zatrix.dev", .topic = "Guides, release notes, and specification reviews", .members = 12, .is_private = false, .joined = true },
    .{ .id = "community", .name = "Community", .alias = "#community:matrix.org", .topic = "Open community discussion and feedback", .members = 42, .is_private = false, .joined = false },
    .{ .id = "product-lab", .name = "Product Lab (Sub-space)", .alias = "#product-lab:zatrix.dev", .topic = "Early prototypes and user research sessions", .members = 19, .is_private = true, .is_subspace = true, .joined = false },
};

pub fn deinit(self: *SpaceOverview) void {
    self.filter.deinit();
    self.join_input.deinit();
    self.create_input.deinit();
}

pub fn view(
    self: *SpaceOverview,
    c: *ui.Context,
    sys: design.System,
    info: SpaceInfo,
    live_rooms: []const Inbox.Room,
    is_preview: bool,
    status_notice: ?[]const u8,
) Action {
    const tk = sys.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    var action: Action = .none;

    const root = ui.div(c).column().grow().hFull().bg(sys.theme.background);
    defer root.end();

    // Header
    {
        const header = ui.div(c).row().wFull().h(48).px(if (compact) 12 else 18).itemsCenter().gap(10).bg(tk.surface_lowest);
        if (compact and design.iconButton(c, "sp-back", .chevron_left, false, sys, "Back")) {
            action = .back_to_timeline;
        }
        design.icon(c, .spaces, 16, tk.on_surface_variant);
        const title_str = if (is_preview) c.print("{s} — Space Directory", .{info.name}) else "Rooms & Directory";
        ui.text(c, title_str, .{ .size = sys.scaleFont(14), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (!compact) {
            if (ui.button(c, "Back to timeline", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                action = .back_to_timeline;
            }
        }
        header.end();
    }
    design.hLine(c, tk.outline_variant);

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(if (compact) 14 else 24).gap(20);
    defer scroll.end();

    const inner = ui.div(c).column().wFull().maxW(880).gap(20);
    defer inner.end();

    if (status_notice) |msg| {
        design.statusChip(c, sys, msg, .info);
    }

    if (!is_preview) {
        // Live session: Join or Create room controls wired to M6 room actions
        const actions_grid = if (compact) ui.div(c).column().wFull().gap(12) else ui.div(c).row().wFull().gap(12);
        {
            const card = design.sectionCard(c, sys);
            ui.text(c, "Join a room", .{ .size = sys.scaleFont(14), .weight = .semibold });
            ui.text(c, "Enter a room alias (#room:server) or room ID (!id:server).", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
            const row = ui.div(c).row().wFull().gap(8).itemsCenter();
            const submitted = ui.textField(c, &self.join_input, .{ .placeholder = "#room:example.org", .width = .fill, .size = 12 }).submitted;
            const clicked = ui.button(c, "Join room", .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
            row.end();
            if (submitted or clicked) {
                const target = std.mem.trim(u8, self.join_input.text(), " \t\r\n");
                if (target.len > 0) action = .{ .join_room = target };
            }
            card.end();
        }
        {
            const card = design.sectionCard(c, sys);
            ui.text(c, "Create a room", .{ .size = sys.scaleFont(14), .weight = .semibold });
            const row = ui.div(c).row().wFull().gap(8).itemsCenter();
            const submitted = ui.textField(c, &self.create_input, .{ .placeholder = "Room name", .width = .fill, .size = 12 }).submitted;
            const clicked = ui.button(c, "Create", .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
            row.end();
            if (Inbox.Crypto.enabled) {
                _ = ui.checkbox(c, "Enable end-to-end encryption", &self.create_encrypted);
            } else {
                self.create_encrypted = false;
            }
            if (submitted or clicked) {
                const name = std.mem.trim(u8, self.create_input.text(), " \t\r\n");
                if (name.len > 0) action = .{ .create_room = .{ .name = name, .encrypted = self.create_encrypted and Inbox.Crypto.enabled } };
            }
            card.end();
        }
        actions_grid.end();

        // Filter header
        {
            const bar = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
            ui.text(c, c.print("Joined Rooms ({d})", .{live_rooms.len}), .{ .size = sys.scaleFont(15), .weight = .semibold });
            const search_wrap = ui.div(c).w(if (compact) c.size.w - 28 else 240);
            _ = ui.textField(c, &self.filter, .{ .placeholder = "Filter rooms...", .width = .fill, .size = 12 });
            search_wrap.end();
            bar.end();
        }

        // Live joined rooms table
        {
            const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
            defer table.end();
            const q = self.filter.text();
            var shown: usize = 0;
            for (live_rooms) |room| {
                if (q.len > 0 and
                    std.ascii.findIgnoreCase(room.title, q) == null and
                    std.ascii.findIgnoreCase(room.id, q) == null) continue;
                if (shown > 0) design.hLine(c, tk.outline_variant);
                shown += 1;
                ui.key(c, room.id);
                const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12).hover(tk.surface_high);
                {
                    const icon_box = ui.div(c).size(30, 30).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1).center();
                    design.icon(c, if (room.encrypted) .lock else .tag, 14, if (room.encrypted) tk.success else tk.on_surface_variant);
                    icon_box.end();
                }
                {
                    const col = ui.div(c).column().grow().gap(2);
                    ui.text(c, room.title, .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
                    ui.text(c, room.id, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                    col.end();
                }
                if (!compact) {
                    design.statusChip(c, sys, if (room.encrypted) "Encrypted" else "Unencrypted", if (room.encrypted) .success else .neutral);
                }
                if (ui.button(c, "Open", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                    action = .{ .open_room = room.id };
                }
                row.end();
            }
            if (shown == 0) {
                const empty = ui.div(c).column().wFull().p(24).itemsCenter().gap(8);
                ui.text(c, if (live_rooms.len == 0) "No joined rooms yet" else "No matching rooms", .{ .size = 13, .color = tk.on_surface_variant });
                if (q.len > 0 and ui.button(c, "Clear filters", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                    self.filter.set("");
                }
                empty.end();
            }
        }

        return action;
    }

    // Space identity banner (preview mode)
    {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const top = if (compact) ui.div(c).column().wFull().gap(12) else ui.div(c).row().wFull().itemsCenter().gap(16);
        {
            const ident = ui.div(c).row().itemsCenter().gap(12).grow();
            const badge_box = ui.div(c).size(46, 46).rounded(sys.radius).bg(sys.theme.accent).center();
            ui.text(c, info.monogram, .{ .size = 16, .weight = .bold, .color = sys.theme.accent_text });
            badge_box.end();
            const text_col = ui.div(c).column().grow().gap(3);
            const title_row = ui.div(c).row().itemsCenter().gap(8).wrapRows(4);
            ui.text(c, info.name, .{ .size = sys.scaleFont(20), .weight = .bold });
            ui.text(c, info.alias, .{ .size = 12, .color = tk.on_surface_variant });
            title_row.end();
            ui.text(c, info.description, .{ .size = sys.scaleFont(13), .color = tk.on_surface_variant, .wrap = true });
            text_col.end();
            ident.end();
        }
        {
            const stats = ui.div(c).row().itemsCenter().gap(14);
            statCell(c, sys, c.print("{d}", .{info.members}), "Members", sys.theme.text);
            ui.div(c).w(1).h(26).bg(tk.surface_highest).end();
            statCell(c, sys, c.print("{d}", .{info.online}), "Online", tk.success);
            ui.div(c).w(1).h(26).bg(tk.surface_highest).end();
            statCell(c, sys, c.print("{d}", .{info.room_count}), "Rooms", sys.theme.text);
            stats.end();
        }
        top.end();
    }

    // Filter header (preview mode)
    {
        const bar = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(12);
        ui.text(c, "Rooms & Sub-spaces", .{ .size = sys.scaleFont(15), .weight = .semibold });
        const search_wrap = ui.div(c).w(if (compact) c.size.w - 28 else 240);
        _ = ui.textField(c, &self.filter, .{ .placeholder = "Filter directory...", .width = .fill, .size = 12 });
        search_wrap.end();
        bar.end();
    }

    // Directory list (preview mode)
    {
        const table = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip();
        defer table.end();
        const q = self.filter.text();
        var shown: usize = 0;
        for (sample_rooms, 0..) |room, idx| {
            if (q.len > 0 and
                std.ascii.findIgnoreCase(room.name, q) == null and
                std.ascii.findIgnoreCase(room.topic, q) == null and
                std.ascii.findIgnoreCase(room.alias, q) == null) continue;
            if (shown > 0) design.hLine(c, tk.outline_variant);
            shown += 1;
            const joined = self.joined_override[idx];

            ui.key(c, room.id);
            const row = ui.div(c).row().wFull().px(14).py(10).itemsCenter().gap(12).hover(tk.surface_high);
            {
                const icon_box = ui.div(c).size(30, 30).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1).center();
                design.icon(c, if (room.is_subspace) .spaces else if (room.is_private) .lock else .tag, 14, if (room.is_private) tk.success else tk.on_surface_variant);
                icon_box.end();
            }
            {
                const col = ui.div(c).column().grow().gap(2);
                const t_row = ui.div(c).row().itemsCenter().gap(6).wrapRows(2);
                ui.text(c, room.name, .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
                if (room.is_subspace) design.badge(c, "Space", tk.surface_high, tk.on_surface_variant, tk.outline_variant);
                t_row.end();
                ui.text(c, room.topic, .{ .size = 12, .color = tk.on_surface_variant, .truncate = .ellipsis });
                col.end();
            }
            if (!compact) {
                ui.text(c, c.print("{d} members", .{room.members}), .{ .size = 11, .color = tk.on_surface_variant });
                design.statusChip(c, sys, if (room.is_private) "Private" else "Public", if (room.is_private) .success else .neutral);
            }
            {
                ui.key(c, "act");
                if (joined) {
                    if (ui.button(c, "Open", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                        action = .{ .open_room = room.id };
                    }
                } else {
                    if (ui.button(c, "Join room", .{ .variant = .primary, .size = 12, .focusable = true }).clicked) {
                        self.joined_override[idx] = true;
                        action = .{ .toggle_join = room.id };
                    }
                }
            }
            row.end();
        }
        if (shown == 0) {
            const empty = ui.div(c).column().wFull().p(24).itemsCenter().gap(8);
            ui.text(c, "No matching rooms in this space", .{ .size = 13, .color = tk.on_surface_variant });
            if (ui.button(c, "Clear filters", .{ .variant = .ghost, .size = 12, .focusable = true }).clicked) {
                self.filter.set("");
            }
            empty.end();
        }
    }

    return action;
}

fn statCell(c: *ui.Context, sys: design.System, value: []const u8, label: []const u8, color: ui.Color) void {
    const col = ui.div(c).column().gap(1);
    ui.text(c, value, .{ .size = sys.scaleFont(16), .weight = .bold, .color = color });
    ui.text(c, label, .{ .size = 11, .color = sys.tokens.on_surface_variant });
    col.end();
}
