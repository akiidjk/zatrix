//! Chooses one of all emojis, a custom emoji or a sticker, by category or pack, by name or with the
//! arrow keys. It floats over the window.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Emoji = @import("Emoji.zig");
const Emotes = @import("../client/Emotes.zig");
const RecentEmoji = @import("../client/RecentEmoji.zig");
const EmojiPicker = @This();
const Text = []const u8;

const grid_w = 9 * 36;
const header_h = 28;
const grid_h = 288;
const width = grid_w + 24;
const height = 44 + 44 + 40 + grid_h + 44;
const max_recent = 2 * 9;
/// Offered until others were used.
const common = [_]Text{ "👍", "👎", "❤️", "😄", "🎉", "👀" };

pub const Tab = enum {
    emoji,
    custom,
    stickers,

    fn columns(self: Tab) usize {
        return switch (self) {
            .emoji => 9,
            .custom => 6,
            .stickers => 4,
        };
    }

    fn cell(self: Tab) f32 {
        return @floatFromInt(grid_w / self.columns());
    }
};

/// What there is to choose from beside the emojis.
pub const Offer = struct {
    /// Those that come first win a name.
    packs: []const []const Emotes.Pack = &.{},
    /// Only a message can be a sticker.
    stickers: bool = false,
};

tab: Tab = .emoji,
query: ui.TextBuffer = .{},
/// 0 is the yellow one.
tone: u3 = 0,
tones_open: bool = false,
/// What the arrow keys chose among the emojis that show.
index: usize = 0,
query_hash: u64 = 0,
/// The ones to offer first. Those of the account, and before them what was used since they were read.
recent: [max_recent]u16 = undefined,
recent_len: usize = 0,
/// Tells whether the list of the account changed.
account_hash: u64 = 0,
/// The scroll box, once it was drawn.
grid: u64 = 0,

pub fn deinit(self: *EmojiPicker) void {
    self.query.deinit();
}

pub fn open(self: *EmojiPicker, c: *ui.Context) void {
    self.query.set("");
    self.query.focus();
    self.tones_open = false;
    self.toTop(c);
    c.changed = true;
}

fn toTop(self: *EmojiPicker, c: *ui.Context) void {
    self.index = 0;
    if (self.grid != 0) ui.setScrollOffset(c, self.grid, .y, 0);
}

/// Takes over the list of the account once it is another one, the best ones first.
pub fn sync(self: *EmojiPicker, list: []const RecentEmoji.Used) void {
    var hash: std.hash.Wyhash = .init(0);
    for (list) |used| std.hash.autoHashStrat(&hash, used, .Deep);
    const next = if (list.len == 0) 0 else hash.final();
    if (next == self.account_hash) return;
    self.account_hash = next;
    self.recent_len = 0;
    for (list) |used| {
        if (self.recent_len == self.recent.len) break;
        // Other clients keep what this one cannot show here, like custom emojis.
        const id: u16 = @intCast(Emoji.find(used.key) orelse continue);
        if (std.mem.findScalar(u16, self.recent[0..self.recent_len], id) != null) continue;
        self.recent[self.recent_len] = id;
        self.recent_len += 1;
    }
}

/// Remembers that this emoji was used.
pub fn use(self: *EmojiPicker, text: Text) void {
    const id = Emoji.find(text) orelse return;
    var next: [max_recent]u16 = undefined;
    next[0] = @intCast(id);
    var len: usize = 1;
    for (self.recent[0..self.recent_len]) |old| if (old != id and len < next.len) {
        next[len] = old;
        len += 1;
    };
    self.recent = next;
    self.recent_len = len;
}

/// Indexes into `Emoji.all()`: the ones that were used, then common ones.
pub fn frequent(self: *const EmojiPicker, out: []u16) []u16 {
    var len = @min(out.len, self.recent_len);
    @memcpy(out[0..len], self.recent[0..len]);
    for (common) |text| {
        if (len == out.len) break;
        const id: u16 = @intCast(Emoji.find(text) orelse continue);
        if (std.mem.findScalar(u16, out[0..len], id) != null) continue;
        out[len] = id;
        len += 1;
    }
    return out[0..len];
}

/// One line of the grid: the name of a category or a pack, or up to `Tab.columns` emojis.
const Line = struct { y: f32, header: ?Text = null, is_pack: bool = false, scope: ?Emotes.Scope = null, category: ?u8 = null, first: usize = 0, len: usize = 0 };

const Shown = struct {
    tab: Tab = .emoji,
    /// Indexes into `Emoji.all()`, or into `images`.
    ids: std.ArrayList(u16) = .empty,
    images: std.ArrayList(Emotes.Image) = .empty,
    lines: std.ArrayList(Line) = .empty,
    h: f32 = 0,

    fn section(self: *Shown, a: std.mem.Allocator, name: Text, category: ?u8, from: usize) !void {
        const count = self.ids.items.len - from;
        if (count == 0) return;
        try self.lines.append(a, .{ .y = self.h, .header = name, .category = category });
        self.h += header_h;
        var at = from;
        const columns = self.tab.columns();
        while (at < self.ids.items.len) : (at += columns) {
            try self.lines.append(a, .{ .y = self.h, .first = at, .len = @min(columns, self.ids.items.len - at) });
            self.h += self.tab.cell();
        }
    }

    /// The images of a pack that match.
    fn pack(self: *Shown, a: std.mem.Allocator, sys: design.System, from_pack: Emotes.Pack, query: Text) !void {
        const from = self.ids.items.len;
        for (from_pack.images) |image| {
            if (if (self.tab == .stickers) !image.sticker else !image.emoji) continue;
            if (std.ascii.findIgnoreCase(image.shortcode, query) == null and std.ascii.findIgnoreCase(image.body, query) == null) continue;
            if (self.images.items.len > std.math.maxInt(u16)) break;
            try self.ids.append(a, @intCast(self.images.items.len));
            try self.images.append(a, image);
        }
        const count = self.lines.items.len;
        try self.section(a, from_pack.name orelse sys.t("Your pack"), null, from);
        if (self.lines.items.len > count) {
            self.lines.items[count].is_pack = true;
            self.lines.items[count].scope = from_pack.scope;
        }
    }

    fn lineOf(self: Shown, index: usize) ?usize {
        for (self.lines.items, 0..) |line, i| if (index >= line.first and index < line.first + line.len) return i;
        return null;
    }
};

fn collect(self: *const EmojiPicker, a: std.mem.Allocator, sys: design.System, offer: Offer, query: Text) !Shown {
    var out: Shown = .{ .tab = self.tab };
    if (self.tab != .emoji) {
        for (offer.packs, 0..) |packs, i| next: for (packs) |pack| {
            // A room can be open and be turned on everywhere.
            for (offer.packs[0..i]) |before| for (before) |known| if (std.mem.eql(u8, known.id, pack.id)) continue :next;
            try out.pack(a, sys, pack, query);
        };
        return out;
    }
    const entries = Emoji.all();
    try out.ids.ensureTotalCapacity(a, entries.len + max_recent);
    if (query.len > 0) {
        for (0..3) |wanted| for (entries, 0..) |entry, i| {
            if (Emoji.rank(entry, query) == @as(u8, @intCast(wanted))) out.ids.appendAssumeCapacity(@intCast(i));
        };
        try out.section(a, i18n.mark("Results"), null, 0);
        return out;
    }
    var buf: [max_recent]u16 = undefined;
    out.ids.appendSliceAssumeCapacity(self.frequent(&buf));
    try out.section(a, i18n.mark("Frequently used"), null, 0);
    for (Emoji.categories, 0..) |category, n| {
        const from = out.ids.items.len;
        for (entries, 0..) |entry, i| if (entry.category == n) out.ids.appendAssumeCapacity(@intCast(i));
        try out.section(a, category.name, @intCast(n), from);
    }
    return out;
}

const Move = enum { left, right, up, down, choose };

/// Takes the keys that walk the grid from the query, which has the focus.
fn takeMove(self: *EmojiPicker, c: *ui.Context) ?Move {
    if (self.query.last_id == 0 or c.focus != self.query.last_id) return null;
    if (c.edits.get(self.query.last_id)) |edit| if (edit.marked != null) return null;
    if (design.takeListKey(c, true)) |key| return switch (key) {
        .up => .up,
        .down => .down,
        .choose => .choose,
    };
    if (c.input.shift or c.input.alt or c.input.ctrl or c.input.cmd) return null;
    const side: Move = found: {
        if (c.input.key) |key| switch (key) {
            .left => break :found .left,
            .right => break :found .right,
            else => {},
        };
        for (c.input.ops) |op| if (op == .command) switch (op.command) {
            .move_left => break :found .left,
            .move_right => break :found .right,
            else => {},
        };
        return null;
    };
    c.input.key = null;
    c.input.ops = &.{};
    c.changed = true;
    return side;
}

pub const Result = union(enum) {
    none,
    close,
    chosen: Text,
    custom: Emotes.Image,
    sticker: Emotes.Image,
    /// Asked for a way to make more of what the tab has.
    add,
};

/// Draws it at `anchor`. What is chosen lives as long as the frame.
pub fn view(self: *EmojiPicker, c: *ui.Context, sys: design.System, anchor: ui.Rect, offer: Offer) Result {
    if (self.tab == .stickers and !offer.stickers) self.tab = .emoji;
    const tk = sys.tokens;
    var result: Result = .none;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const pop = design.popover(c, sys, "emoji-picker", anchor, width, height);
    defer pop.end();
    if (pop.beside) result = .close;

    const move = self.takeMove(c);
    {
        const bar = ui.div(c).row().wFull().h(44).px(8).itemsCenter().gap(6);
        defer bar.end();
        const hint = if (self.tab == .stickers) sys.t("Search stickers") else sys.t("Search emojis");
        _ = ui.textField(c, &self.query, .{ .placeholder = hint, .width = .fill, .size = sys.size(.body) });
    }
    {
        const bar = ui.div(c).row().wFull().h(44).px(8).itemsCenter();
        defer bar.end();
        var index: usize = @backingInt(self.tab);
        const names: []const Text = &.{ sys.t("Emoji"), sys.t("Custom emoji"), sys.t("Stickers") };
        if (design.segmented(c, sys, names[0..if (offer.stickers) 3 else 2], &index)) {
            self.tab = @fromBackingInt(@as(u2, @intCast(index)));
            self.toTop(c);
            self.query.focus();
        }
    }
    const cell = self.tab.cell();
    const query = c.print("{s}", .{std.mem.trim(u8, self.query.text(), " :")});
    const hash = std.hash.Wyhash.hash(0, query);
    if (hash != self.query_hash) self.toTop(c);
    self.query_hash = hash;
    const shown = self.collect(c.alloc(), sys, offer, query) catch return result;
    const ids = shown.ids.items;
    self.index = @min(self.index, ids.len -| 1);
    var picked: ?usize = null;
    if (move) |to| {
        if (shown.lineOf(self.index)) |at| switch (to) {
            .left => self.index -|= 1,
            .right => self.index = @min(self.index + 1, ids.len - 1),
            .choose => picked = self.index,
            .up, .down => {
                const column = self.index - shown.lines.items[at].first;
                var next = at;
                while (true) {
                    if (to == .up and next == 0 or to == .down and next + 1 == shown.lines.items.len) break;
                    if (to == .up) next -= 1 else next += 1;
                    const line = shown.lines.items[next];
                    if (line.len == 0) continue;
                    self.index = line.first + @min(column, line.len - 1);
                    break;
                }
            },
        };
        if (self.grid != 0) if (shown.lineOf(self.index)) |at| {
            const y = shown.lines.items[at].y;
            const top = ui.scrollOffset(c, self.grid, .y);
            // With the name of the category over its first line.
            if (y - header_h < top) ui.setScrollOffset(c, self.grid, .y, @max(0, y - header_h));
            const room: f32 = if (self.tab == .emoji) grid_h else grid_h + 40;
            if (y + cell > top + room) ui.setScrollOffset(c, self.grid, .y, y + cell - room);
        };
    }

    const top = if (self.grid != 0) ui.scrollOffset(c, self.grid, .y) else 0;
    if (self.tab == .emoji) {
        const tabs = ui.div(c).row().wFull().h(40).px(8).itemsCenter().justifyBetween();
        defer tabs.end();
        var current: ?usize = null;
        for (shown.lines.items) |line| if (line.y <= top + 1) if (line.header != null) {
            current = if (line.category) |n| n else null;
        };
        for (Emoji.categories, 0..) |category, i| {
            ui.key(c, category.name);
            const tab = ui.div(c).size(34, 32).center().rounded(sys.radius).bg(if (current == i) tk.surface_highest else tk.surface_highest.alpha(0)).hover(tk.surface_high).control().tooltip(sys.tr(category.name), .{});
            defer tab.end();
            ui.access.describe(c, tab.index, .{ .role = .button, .label = sys.tr(category.name), .selected = current == i });
            ui.text(c, category.icon, .{ .size = 16 });
            if (!c.interact(tab.index, .{ .focusable = true }).clicked) continue;
            self.query.set("");
            self.query_hash = std.hash.Wyhash.hash(0, "");
            const all = self.collect(c.alloc(), sys, offer, "") catch continue;
            for (all.lines.items) |line| if (line.category) |n| if (n == i and self.grid != 0) {
                ui.setScrollOffset(c, self.grid, .y, line.y);
                self.index = @min(all.ids.items.len - 1, all.lines.items[all.lineOf(self.index) orelse 0].first);
            };
            self.query.focus();
            c.changed = true;
        }
    }
    design.hLine(c, tk.outline_variant);

    const entries = Emoji.all();
    var named: ?usize = if (ids.len > 0) ids[self.index] else null;
    var buf: [Emoji.max_len]u8 = undefined;
    const view_h: f32 = if (self.tab == .emoji) grid_h else grid_h + 40;
    {
        ui.key(c, "emoji-grid");
        const grid = ui.div(c).column().wFull().h(view_h).scrollY().px(8);
        defer grid.end();
        self.grid = grid.id();
        if (ids.len == 0) {
            const none = ui.div(c).wFull().h(120).px(16).center();
            const text = if (self.tab == .emoji or (query.len > 0 and self.tab == .custom))
                sys.t("No emoji found")
            else if (query.len > 0)
                sys.t("No sticker found")
            else
                sys.t("Neither your account nor this room has a pack with any. Add pictures of your own to use them here.");
            ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
            none.end();
        }
        // Only what is in view is built.
        var from: usize = 0;
        while (from < shown.lines.items.len and shown.lines.items[from].y + 4 * cell < top) from += 1;
        var to = from;
        while (to < shown.lines.items.len and shown.lines.items[to].y < top + view_h + 4 * cell) to += 1;
        const end_y = if (to < shown.lines.items.len) shown.lines.items[to].y else shown.h;
        if (from < shown.lines.items.len) ui.div(c).w(1).h(shown.lines.items[from].y).end();
        for (shown.lines.items[from..to]) |line| {
            if (line.header) |name| {
                ui.key(c, c.print("head:{d}", .{line.y}));
                const head = ui.div(c).row().wFull().h(header_h).px(4).itemsCenter().gap(6);
                ui.text(c, if (line.is_pack) name else sys.tr(name), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
                if (line.scope) |scope| {
                    ui.spacer(c);
                    const scope_label = switch (scope) {
                        .personal => sys.t("Profile"),
                        .global_room => sys.t("All rooms"),
                        .room => sys.t("This room"),
                        .space => sys.t("Space"),
                    };
                    const bg = if (scope == .personal) tk.primary_container else tk.surface_high;
                    const fg = if (scope == .personal) tk.on_primary_container else tk.on_surface_variant;
                    design.badge(c, sys, scope_label, bg, fg, tk.outline_variant);
                }
                head.end();
                continue;
            }
            ui.key(c, c.print("line:{d}", .{line.first}));
            const row = ui.div(c).row().wFull().h(cell);
            defer row.end();
            for (ids[line.first..][0..line.len], line.first..) |id, i| {
                ui.key(c, c.print("cell:{d}", .{i}));
                const on = i == self.index;
                const box = ui.div(c).size(cell, cell).center().rounded(sys.radius).bg(if (on) tk.surface_highest else tk.surface_highest.alpha(0)).hover(tk.surface_high).control();
                defer box.end();
                // The arrow keys choose, from the field, and Tab goes past.
                ui.access.describe(c, box.index, .{ .role = .option, .label = if (self.tab == .emoji) entries[id].name else shown.images.items[id].body, .selected = on });
                if (self.tab == .emoji) {
                    ui.text(c, c.print("{s}", .{Emoji.withTone(entries[id], self.tone, &buf)}), .{ .size = 22 });
                } else drawImage(c, sys, box, shown.images.items[id], cell - 12);
                const it = box.interaction();
                if (it.hovered) named = id;
                if (it.clicked) picked = i;
            }
        }
        ui.div(c).w(1).h(@max(0, shown.h - end_y)).end();
    }
    design.hLine(c, tk.outline_variant);
    {
        const foot = ui.div(c).row().wFull().h(43).px(10).itemsCenter().gap(8);
        defer foot.end();
        const hand = entries[Emoji.find("✋").?];
        if (self.tab != .emoji) {
            if (named) |id| {
                const chosen = shown.images.items[id];
                ui.text(c, if (self.tab == .stickers) chosen.body else c.print(":{s}:", .{chosen.shortcode}), .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
            }
            ui.spacer(c);
            if (ui.button(c, if (self.tab == .stickers) sys.t("Add sticker") else sys.t("Add emoji"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true }).clicked) result = .add;
        } else if (self.tones_open) {
            for (0..6) |tone| {
                ui.key(c, c.print("tone:{d}", .{tone}));
                if (toneButton(c, sys, hand, @intCast(tone), self.tone == tone, sys.tr(tone_names[tone]))) {
                    self.tone = @intCast(tone);
                    self.tones_open = false;
                    c.changed = true;
                }
            }
        } else {
            if (named) |id| {
                ui.text(c, c.print("{s}", .{Emoji.withTone(entries[id], self.tone, &buf)}), .{ .size = 22 });
                ui.text(c, entries[id].name, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
            }
            ui.spacer(c);
            ui.key(c, "tone");
            if (toneButton(c, sys, hand, self.tone, false, sys.t("Skin tone"))) {
                self.tones_open = true;
                c.changed = true;
            }
        }
    }
    if (picked) |i| {
        c.changed = true;
        if (self.tab == .custom) return .{ .custom = shown.images.items[ids[i]] };
        if (self.tab == .stickers) return .{ .sticker = shown.images.items[ids[i]] };
        const entry = entries[ids[i]];
        return .{ .chosen = c.print("{s}", .{Emoji.withTone(entry, self.tone, &buf)}) };
    }
    return result;
}

fn drawImage(c: *ui.Context, sys: design.System, box: ui.Div, chosen: Emotes.Image, side: f32) void {
    const rect = c.rects.get(c.node(box.index).id);
    if (rect == null) c.frameIn(0);
    const seen = if (rect) |r| r.y < c.size.h and r.y + r.h > 0 else false;
    if (sys.pictures) |pictures| if (pictures.emote(c, chosen.url, side, side, seen)) return;
    ui.text(c, chosen.shortcode, .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
}

const tone_names = [_]Text{ i18n.mark("Default skin tone"), i18n.mark("Light skin tone"), i18n.mark("Medium-light skin tone"), i18n.mark("Medium skin tone"), i18n.mark("Medium-dark skin tone"), i18n.mark("Dark skin tone") };

fn toneButton(c: *ui.Context, sys: design.System, hand: Emoji.Entry, tone: u3, on: bool, label: Text) bool {
    var buf: [Emoji.max_len]u8 = undefined;
    const box = ui.div(c).size(34, 32).center().rounded(sys.radius).bg(if (on) sys.tokens.surface_highest else sys.tokens.surface_highest.alpha(0)).hover(sys.tokens.surface_high).control().tooltip(label, .{});
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = label, .selected = on });
    ui.text(c, c.print("{s}", .{Emoji.withTone(hand, tone, &buf)}), .{ .size = 18 });
    return c.interact(box.index, .{ .focusable = true }).clicked;
}
