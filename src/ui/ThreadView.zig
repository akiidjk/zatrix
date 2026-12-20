const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const ThreadView = @This();

/// View-model types ready to be wired to Matrix `m.thread` relations in M6/M7.
pub const Reply = struct {
    sender: []const u8,
    initials: []const u8,
    time: []const u8,
    body: []const u8,
};

draft: ui.TextBuffer = .{},
local_replies: std.ArrayList([]u8) = .empty,

pub const sample_root: Reply = .{
    .sender = "Elena Rostova",
    .initials = "ER",
    .time = "14:08",
    .body = "Updated the Q4 workspace milestones and shared the revised timeline with the design and product teams.",
};

pub const sample_replies = [_]Reply{
    .{ .sender = "Marcus Vance", .initials = "MV", .time = "14:12", .body = "Does this also include the updated theme customizer specs?" },
    .{ .sender = "Elena Rostova", .initials = "ER", .time = "14:14", .body = "Yes — live accent presets and density controls are included." },
    .{ .sender = "Sora Takahashi", .initials = "ST", .time = "14:17", .body = "Checked on desktop and compact window layouts. Looks clean." },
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

/// Renders the contextual Thread View panel. Returns `true` if the user clicked Close.
pub fn view(
    self: *ThreadView,
    c: *ui.Context,
    sys: design.System,
    allocator: std.mem.Allocator,
    room_title: []const u8,
    current_user: []const u8,
    read_only: bool,
    is_preview: bool,
) bool {
    const tk = sys.tokens;
    var closed = false;

    const wrap = ui.div(c).column().wFull().grow().bg(tk.surface_low);
    defer wrap.end();

    // Thread Header
    {
        const hdr = ui.div(c).row().wFull().px(12).py(10).itemsCenter().gap(8).bg(tk.surface_lowest);
        design.icon(c, .forum, 15, tk.on_surface_variant);
        ui.text(c, c.print("Thread in {s}", .{room_title}), .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
        ui.spacer(c);
        if (design.iconButton(c, "thread-close", .close, false, sys, "Close thread")) {
            closed = true;
        }
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (!is_preview) {
        const empty = ui.div(c).column().wFull().grow().p(20).itemsCenter().justifyCenter().gap(8);
        design.icon(c, .forum, 22, tk.on_surface_variant);
        ui.text(c, "No active threads", .{ .size = sys.scaleFont(14), .weight = .semibold });
        ui.text(c, "Matrix thread relations (m.thread) are planned for Z7. Messages stay in the main room timeline.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
        empty.end();
        return closed;
    }

    // Root message card (preview mode only)
    {
        const root_box = ui.div(c).column().wFull().p(12).gap(6).bg(tk.surface);
        renderReplyRow(c, sys, sample_root);
        root_box.end();
    }
    design.hLine(c, tk.outline_variant);

    // Replies stream
    {
        ui.key(c, "thread-replies");
        const stream = ui.div(c).column().wFull().grow().scrollY().p(12).gap(12);
        for (sample_replies) |rep| {
            renderReplyRow(c, sys, rep);
        }
        for (self.local_replies.items, 0..) |body, i| {
            ui.key(c, c.print("local-reply:{d}", .{i}));
            renderReplyRow(c, sys, .{
                .sender = current_user,
                .initials = "YO",
                .time = "Now",
                .body = body,
            });
        }
        stream.end();
    }

    design.hLine(c, tk.outline_variant);

    // Thread reply composer
    {
        const comp = ui.div(c).column().wFull().p(10).gap(6).bg(tk.surface);
        if (read_only) {
            ui.text(c, "Thread replies are disabled in read-only or encrypted rooms.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
        } else {
            const box = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
            const submitted = ui.textField(c, &self.draft, .{
                .placeholder = "Reply in thread...",
                .width = .fill,
                .size = sys.scaleFont(12),
                .multiline = true,
            }).submitted;
            const foot = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            ui.text(c, "In thread (preview)", .{ .size = 11, .color = tk.on_surface_variant });
            const clicked = ui.button(c, "Reply", .{ .variant = .primary, .size = 12, .focusable = true }).clicked;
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

    return closed;
}

fn renderReplyRow(c: *ui.Context, sys: design.System, rep: Reply) void {
    const tk = sys.tokens;
    const row = ui.div(c).row().wFull().gap(8);
    {
        const av = ui.div(c).size(26, 26).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        ui.text(c, rep.initials, .{ .size = 10, .weight = .bold });
        av.end();
    }
    {
        const col = ui.div(c).column().grow().gap(2);
        const meta = ui.div(c).row().wFull().itemsCenter().gap(6);
        ui.text(c, rep.sender, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, rep.time, .{ .size = 11, .color = tk.on_surface_variant });
        meta.end();
        ui.text(c, rep.body, .{ .size = sys.scaleFont(12), .color = sys.theme.text, .wrap = true });
        col.end();
    }
    row.end();
}
