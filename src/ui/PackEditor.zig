//! Makes and changes packs of custom emojis and stickers: the one of the account in the settings, and
//! those of a room or a Space in its settings. What shows comes with the sync, so a change shows once
//! the server has it.
const std = @import("std");
const matrix = @import("matrix");
const i18n = @import("../i18n.zig");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Emotes = Inbox.Emotes;
const PackChange = Inbox.PackChange;
const PackEditor = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

const max_pack_name = 100;

pub const Tab = enum {
    emojis,
    stickers,

    fn usage(self: Tab) PackChange.Usage {
        return if (self == .emojis) .emoji else .sticker;
    }

    fn has(self: Tab, image: Emotes.Image) bool {
        return if (self == .emojis) image.emoji else image.sticker;
    }

    fn count(self: Tab, pack: Emotes.Pack) usize {
        var n: usize = 0;
        for (pack.images) |image| n += @intFromBool(self.has(image));
        return n;
    }
};

pub const Env = struct {
    io: std.Io,
    worker: *Inbox.Worker,
    /// Null for the pack of the account.
    room_id: ?Text = null,
    is_space: bool = false,
    /// Packs belonging to this view (account packs for Settings, or this room/Space's packs).
    packs: []const Emotes.Pack = &.{},
    /// Account-wide packs (including room packs enabled everywhere), used to reflect global toggles.
    global_packs: []const Emotes.Pack = &.{},
    /// Null while that is not known yet.
    may_change: ?bool = true,

    fn canChange(self: Env) bool {
        return self.may_change orelse false;
    }
};

/// Pictures that go into one pack, one after the other.
const Queue = struct {
    arena: std.heap.ArenaAllocator,
    room_id: ?Text,
    state_key: Text,
    pack_name: ?Text,
    usage: PackChange.Usage,
    paths: []const Text,
    next: usize = 0,
    failed: usize = 0,
};

/// What is open in the page. A number is the hash of a pack, or of a picture in it.
const Form = union(enum) { none, picture: u64, removal: u64, title: u64, new };

form: Form = .none,
name: ui.TextBuffer = .{},
/// Of the picture in the form.
usage: usize = 0,
/// What the page shows, and what the next pictures are for.
tab: Tab = .emojis,
/// Where the picture in the form goes once it is saved.
next_tab: ?Tab = null,
queue: ?Queue = null,
/// The running request.
running: ?u64 = null,
/// The hash of the pack that the notice is about.
notice_at: u64 = 0,
notice: std.ArrayList(u8) = .empty,
notice_failed: bool = false,
/// The hash of the room whose packs show.
place: u64 = 0,
/// Of the last frame, for the texts that are kept.
locale: i18n.Locale = .en,

pub fn deinit(self: *PackEditor) void {
    if (self.queue) |*queue| queue.arena.deinit();
    self.notice.deinit(gpa);
    self.name.deinit();
    self.* = .{};
}

/// Closes what is open in the page. False if nothing is.
pub fn escape(self: *PackEditor) bool {
    if (self.form == .none) return false;
    self.form = .none;
    return true;
}

fn say(self: *PackEditor, is_failure: bool, comptime format: Text, args: anytype) void {
    const text = self.locale.allocPrint(gpa, format, args) catch return;
    defer gpa.free(text);
    if (self.notice.items.len > 0) self.notice.append(gpa, '\n') catch return;
    self.notice.appendSlice(gpa, text) catch return;
    if (is_failure) self.notice_failed = true;
}

fn quiet(self: *PackEditor, at: u64) void {
    self.notice.clearRetainingCapacity();
    self.notice_failed = false;
    self.notice_at = at;
}

fn stopQueue(self: *PackEditor) void {
    if (self.queue) |*queue| queue.arena.deinit();
    self.queue = null;
}

/// Uploads these files into a pack. With a name, the pack is a new one.
pub fn add(self: *PackEditor, worker: *Inbox.Worker, room_id: ?Text, state_key: Text, pack_name: ?Text, paths: []const Text) void {
    if (self.running != null or paths.len == 0) return;
    self.quiet(packHash(room_id, state_key));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    self.queue = queue: {
        const place = .{ room_id, state_key, pack_name, paths };
        const kept = Inbox.Action.clone(arena.allocator(), place) catch {
            arena.deinit();
            return self.say(true, i18n.mark("Could not queue the request."), .{});
        };
        break :queue .{ .arena = arena, .room_id = kept[0], .state_key = kept[1], .pack_name = kept[2], .paths = kept[3], .usage = self.tab.usage() };
    };
    self.addNext(worker);
}

fn addNext(self: *PackEditor, worker: *Inbox.Worker) void {
    const queue = &self.queue.?;
    if (queue.next == queue.paths.len) {
        const count = queue.paths.len - queue.failed;
        self.stopQueue();
        if (count == 1) self.say(false, i18n.mark("Added 1 picture."), .{}) else if (count > 1) self.say(false, i18n.mark("Added {d} pictures."), .{count});
        return;
    }
    const path = queue.paths[queue.next];
    const shortcode = PackChange.shortcodeOf(queue.arena.allocator(), path) catch "picture";
    self.submit(worker, .{ .room_id = queue.room_id, .state_key = queue.state_key, .edit = .{ .add = .{
        .path = path,
        .shortcode = shortcode,
        .usage = queue.usage,
        .pack_name = queue.pack_name,
    } } });
}

fn submit(self: *PackEditor, worker: *Inbox.Worker, change: PackChange) void {
    self.running = worker.submit(.{ .change_pack = change });
    if (self.running != null) return;
    self.next_tab = null;
    self.stopQueue();
    self.say(true, i18n.mark("Could not queue the request."), .{});
}

fn setGlobal(self: *PackEditor, worker: *Inbox.Worker, room_id: Text, state_key: Text, enabled: bool, at: u64) void {
    if (self.running != null) return;
    self.quiet(at);
    self.running = worker.submit(.{ .set_pack_global = .{ .room_id = room_id, .state_key = state_key, .enabled = enabled } });
    if (self.running == null) self.say(true, i18n.mark("Could not queue the request."), .{});
}

/// Takes the answer to a request of this. False for any other action, which the caller keeps.
pub fn complete(self: *PackEditor, worker: *Inbox.Worker, action: *Inbox.Action) bool {
    if (self.running != action.id) return false;
    defer action.deinit();
    self.running = null;
    const failure: ?Inbox.Action.Failure.Kind = if (action.outcome.? == .failed) action.outcome.?.failed.kind else null;
    const is_global_toggle = action.request == .set_pack_global;
    const queue = if (self.queue) |*queue| queue else {
        if (failure) |kind| self.say(true, i18n.mark("That did not work: {s}"), .{self.locale.tr(kind.text())}) else if (!is_global_toggle) {
            self.form = .none;
            if (self.next_tab) |tab| self.tab = tab;
        }
        if (!is_global_toggle) self.next_tab = null;
        return true;
    };
    const file = design.clipTo(std.fs.path.basename(queue.paths[queue.next]), 60);
    queue.next += 1;
    if (failure) |kind| {
        queue.failed += 1;
        switch (kind) {
            .file => self.say(true, i18n.mark("{s} cannot be read, or is no PNG, JPEG, GIF or WebP picture."), .{file}),
            .too_large => self.say(true, i18n.mark("{s} is too large. The limit is 8 MB, and your server may allow less."), .{file}),
            else => {
                self.say(true, i18n.mark("{s} was not added: {s}"), .{ file, self.locale.tr(kind.text()) });
                // The others would fail in the same way.
                queue.failed += queue.paths.len - queue.next;
                queue.next = queue.paths.len;
            },
        }
    }
    self.addNext(worker);
    return true;
}

const usages = [_]PackChange.Usage{ .both, .emoji, .sticker };

fn usageOf(image: Emotes.Image) usize {
    return if (image.emoji and image.sticker) 0 else if (image.emoji) 1 else 2;
}

fn usageNames(sys: design.System) [3]Text {
    return .{ sys.t("Emoji and sticker"), sys.t("Emoji"), sys.t("Sticker") };
}

fn packHash(room_id: ?Text, state_key: Text) u64 {
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, room_id orelse ""), state_key);
}

/// Tells which part of the ID of a pack is its state key. Null for a pack of elsewhere.
fn stateKey(room_id: ?Text, pack: Emotes.Pack) ?Text {
    const room = room_id orelse return if (std.mem.eql(u8, pack.id, "own")) "" else null;
    if (!std.mem.startsWith(u8, pack.id, room) or pack.id.len == room.len or pack.id[room.len] != '/') return null;
    return pack.id[room.len + 1 ..];
}

pub fn view(self: *PackEditor, c: *ui.Context, sys: design.System, env: Env) void {
    self.locale = sys.locale;
    const tk = sys.tokens;
    const place = std.hash.Wyhash.hash(0, env.room_id orelse "");
    if (place != self.place) {
        self.place = place;
        self.next_tab = null;
        self.form = .none;
        if (self.running == null) self.quiet(0);
    }
    if (env.may_change == false) self.form = .none;
    {
        const header = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(6);
        defer header.end();
        ui.text(c, if (env.room_id == null) sys.t("Your emojis and stickers") else sys.t("Emojis and stickers"), .{ .size = sys.size(.title), .weight = .semibold });
        if (env.room_id == null) {
            design.badge(c, sys, sys.t("Profile · All rooms"), tk.primary_container, tk.on_primary_container, tk.outline_variant);
        } else if (env.is_space) {
            design.badge(c, sys, sys.t("This Space · All its rooms"), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
        } else {
            design.badge(c, sys, sys.t("This room"), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
        }
    }
    ui.text(c, if (env.room_id == null)
        sys.t("Saved on your profile. You can use these in every room and Space, and anyone reading your message sees them.")
    else if (env.is_space)
        sys.t("Shared by everyone in this Space and its rooms. Turn on “Use in all rooms” on any pack to carry it to other chats too.")
    else
        sys.t("Shared by everyone in this room. Turn on “Use in all rooms” on any pack to use it in other chats too."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });

    if (!env.canChange()) {
        ui.text(c, if (env.may_change == null) sys.t("Loading room permissions…") else sys.t("Your role does not allow changes here."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    }
    {
        var counts: [2]usize = @splat(0);
        for (env.packs) |pack| if (stateKey(env.room_id, pack) != null) {
            for (&counts, std.enums.values(Tab)) |*sum, tab| sum.* += tab.count(pack);
        };
        for ([_]Text{ "Emojis", "Stickers" }, std.enums.values(Tab)) |title, tab| {
            if (!sys.anchor(c, title)) continue;
            self.next_tab = null;
            if (self.tab == tab) continue;
            self.tab = tab;
            self.form = .none;
        }
        ui.key(c, "pack-tabs");
        const row = ui.div(c).row().wFull().gap(4);
        defer row.end();
        for (std.enums.values(Tab), counts, [_]Text{ sys.t("Emojis"), sys.t("Stickers") }) |tab, count, label| {
            if (!design.tabButton(c, @tagName(tab), c.print("{s} ({d})", .{ label, count }), self.tab == tab, sys)) continue;
            self.tab = tab;
            self.next_tab = null;
            self.form = .none;
        }
    }
    const add_label = if (self.tab == .emojis) sys.t("Add emojis…") else sys.t("Add stickers…");

    const idle = self.running == null and env.worker.ready and !env.worker.offline;
    var count: usize = 0;
    var is_told = false;
    for (env.packs) |pack| {
        const state_key = stateKey(env.room_id, pack) orelse continue;
        count += 1;
        if (self.viewPack(c, sys, env, pack, state_key, add_label, idle)) is_told = true;
    }
    const first_hash = packHash(env.room_id, "");
    if (count == 0) {
        const card = design.sectionCard(c, sys);
        defer card.end();
        const center = ui.div(c).column().wFull().py(12).itemsCenter().gap(12);
        defer center.end();
        design.emptyState(c, sys, .smile, null, if (self.tab == .emojis) sys.t("No emojis yet") else sys.t("No stickers yet"), if (env.canChange()) sys.t("Add pictures from this device. The name of each file becomes its shortcode, like :party:.") else null);
        if (env.canChange() and ui.button(c, add_label, .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked)
            self.pick(env.worker, env.room_id, "", null, first_hash);
    } else if (env.room_id != null and env.canChange()) {
        if (self.form == .new) {
            const card = design.sectionCard(c, sys);
            defer card.end();
            const enter = sys.field(c, &self.name, sys.t("Name of the new pack"), "", false);
            const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
            defer row.end();
            const name = std.mem.trim(u8, self.name.text(), " \t\r\n");
            const can_make = idle and name.len > 0 and name.len <= max_pack_name;
            const pressed = ui.button(c, add_label, .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !can_make }).clicked;
            if ((pressed or enter) and can_make) {
                const key = matrix.send.newTransactionId(env.io);
                self.pick(env.worker, env.room_id, &key, name, packHash(env.room_id, &key));
                if (self.queue != null) self.form = .none;
            }
            if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) self.form = .none;
        } else if (ui.button(c, sys.t("New pack…"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked) self.openForm(c, .new, "");
    }
    if (env.room_id == null and self.viewGlobalPacks(c, sys, env, idle)) is_told = true;
    // A pack that is new shows only with the first picture; render any unplaced notice once.
    if (!is_told) self.viewNotice(c, sys);
    if (env.canChange()) ui.text(c, sys.t("Up to 8 MB for each picture. Pictures are never encrypted, and anyone with their address can load them. A photo is sent as it is, also with the place if the camera saved it."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
}

fn viewGlobalPacks(self: *PackEditor, c: *ui.Context, sys: design.System, env: Env, idle: bool) bool {
    const tk = sys.tokens;
    var global_count: usize = 0;
    for (env.packs) |pack| if (pack.scope == .global_room and pack.room_id != null) {
        global_count += 1;
    };
    const section = ui.div(c).column().wFull().gap(8).pt(8);
    defer section.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(4);
        defer head.end();
        _ = sys.anchor(c, "From rooms and Spaces");
        ui.text(c, sys.t("From rooms and Spaces"), .{ .size = sys.size(.title), .weight = .semibold });
        if (global_count > 0) design.badge(c, sys, c.print("{d}", .{global_count}), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
    }
    ui.text(c, sys.t("Room and Space packs you enabled for all rooms. Turning one off here keeps it inside its original room."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
    const card = design.sectionCard(c, sys);
    defer card.end();
    if (global_count == 0) {
        ui.text(c, sys.t("No room or Space packs enabled yet. Open a room or Space’s Settings → Emojis and stickers and turn on “Use in all rooms” on any pack you want everywhere."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
        return false;
    }
    var drawn: usize = 0;
    var is_told = false;
    for (env.packs) |pack| {
        if (pack.scope != .global_room) continue;
        const rid = pack.room_id orelse continue;
        if (drawn > 0) design.hLine(c, tk.outline_variant);
        drawn += 1;
        const hash = packHash(rid, pack.state_key);
        const title = design.clip(pack.name orelse pack.room_name orelse sys.t("Room pack"));
        const emoji_count = Tab.emojis.count(pack);
        const sticker_count = Tab.stickers.count(pack);
        const counts = if (emoji_count > 0 and sticker_count > 0)
            c.print("{s} · {s}", .{
                sys.count(c, emoji_count, "1 emoji", "{d} emojis"),
                sys.count(c, sticker_count, "1 sticker", "{d} stickers"),
            })
        else if (emoji_count > 0)
            sys.count(c, emoji_count, "1 emoji", "{d} emojis")
        else
            sys.count(c, sticker_count, "1 sticker", "{d} stickers");
        ui.key(c, c.print("global-pack:{x}", .{hash}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(12).py(2).control();
        const words = ui.div(c).column().grow().minW(0).gap(2);
        {
            const title_row = ui.div(c).row().wFull().itemsCenter().gap(6).wrapRows(4);
            defer title_row.end();
            ui.text(c, title, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
            if (pack.is_named) if (pack.room_name) |source| {
                design.badge(c, sys, sys.fmt(c, "From {s}", .{design.clip(source)}), tk.surface_high, tk.on_surface_variant, tk.outline_variant);
            };
        }
        ui.text(c, counts, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        words.end();
        const it = c.interact(row.index, .{ .focusable = true });
        const switch_target = if (pack.is_named and pack.room_name != null)
            c.print("{s} ({s})", .{ title, design.clip(pack.room_name.?) })
        else
            title;
        c.addA11y(row.index, .switch_toggle, sys.fmt(c, "Use {s} in all rooms", .{switch_target}), "", true, idle);
        switchPill(c, it.id, true, idle);
        row.end();
        if (idle and it.clicked) {
            c.changed = true;
            self.setGlobal(env.worker, rid, pack.state_key, false, hash);
        }
        if (self.notice_at == hash) {
            is_told = true;
            self.viewNotice(c, sys);
        }
    }
    return is_told;
}

fn switchPill(c: *ui.Context, id: u64, on: bool, enabled: bool) void {
    const t = c.animate(id, 0, if (on) 1 else 0, 16);
    var track = ui.div(c).row().size(40, 24).rounded(12).pl(2 + t * 16).pt(2).bg(c.theme.track.mix(c.theme.success, t));
    if (!enabled) track = track.opacity(0.45);
    ui.div(c).size(20, 20).rounded(10).bg(c.theme.knob).end();
    track.end();
}

fn openForm(self: *PackEditor, c: *ui.Context, form: Form, text: Text) void {
    if (self.running == null) self.quiet(0);
    self.form = form;
    self.name.set(text);
    if (form != .removal) self.name.focus();
    c.changed = true;
}

fn viewNotice(self: *PackEditor, c: *ui.Context, sys: design.System) void {
    if (self.queue) |queue| {
        ui.text(c, sys.fmt(c, "Adding picture {d} of {d}…", .{ queue.next + 1, queue.paths.len }), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    } else if (self.running != null) ui.text(c, sys.t("Working…"), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    if (self.notice.items.len > 0) ui.text(c, self.notice.items, .{ .size = sys.size(.label), .color = if (self.notice_failed) sys.tokens.warning else sys.tokens.on_surface_variant, .wrap = true });
}

/// Returns whether the notice shows in it.
fn viewPack(self: *PackEditor, c: *ui.Context, sys: design.System, env: Env, pack: Emotes.Pack, state_key: Text, add_label: Text, idle: bool) bool {
    const tk = sys.tokens;
    const hash = packHash(env.room_id, state_key);
    ui.key(c, c.print("pack:{x}", .{hash}));
    const card = design.sectionCard(c, sys);
    defer card.end();
    if (std.meta.eql(self.form, .{ .title = hash })) {
        const enter = sys.field(c, &self.name, sys.t("Name of the pack"), "", false);
        const name = std.mem.trim(u8, self.name.text(), " \t\r\n");
        if (self.formButtons(c, sys, idle and name.len <= max_pack_name, enter)) self.send(env, state_key, hash, .{ .rename = name });
    } else {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(6);
        defer row.end();
        ui.text(c, design.clip(pack.name orelse sys.t("Your pack")), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
        const count = self.tab.count(pack);
        ui.text(c, if (self.tab == .emojis) sys.count(c, count, "1 emoji", "{d} emojis") else sys.count(c, count, "1 sticker", "{d} stickers"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
        ui.spacer(c);
        if (env.canChange()) {
            if (design.iconButton(c, "pack-title", .edit, false, sys, sys.t("Rename pack"))) self.openForm(c, .{ .title = hash }, if (pack.is_named) pack.name.? else "");
            if (ui.button(c, add_label, .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked) self.pick(env.worker, env.room_id, state_key, null, hash);
        }
    }
    const is_told = self.notice_at == hash;
    if (env.room_id) |rid| {
        const is_global = Emotes.isGlobal(env.global_packs, rid, state_key);
        const pack_title = design.clip(pack.name orelse sys.t("Room pack"));
        design.hLine(c, tk.outline_variant);
        ui.key(c, "pack-global");
        const global_row = ui.div(c).row().wFull().itemsCenter().gap(12).py(2).control();
        const words = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, sys.t("Use in all rooms"), .{ .size = sys.size(.label), .weight = .semibold });
        ui.text(c, if (is_global)
            sys.t("Enabled on your profile — available in every chat.")
        else
            sys.t("Carry this pack to every room and Space on your account."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        words.end();
        const it = c.interact(global_row.index, .{ .focusable = true });
        c.addA11y(global_row.index, .switch_toggle, sys.fmt(c, "Use {s} in all rooms", .{pack_title}), "", is_global, idle);
        switchPill(c, it.id, is_global, idle);
        global_row.end();
        if (idle and it.clicked) {
            c.changed = true;
            self.setGlobal(env.worker, rid, state_key, !is_global, hash);
        }
    }
    if (is_told and (self.form == .none or std.meta.eql(self.form, .{ .title = hash }))) self.viewNotice(c, sys);
    // ponytail: all rows are drawn. An event holds 64 KB, so a pack has a few hundred at most.
    if (self.tab.count(pack) == 0) ui.text(c, if (self.tab == .emojis) sys.t("No emojis yet") else sys.t("No stickers yet"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
    for (pack.images) |image| {
        if (!self.tab.has(image)) continue;
        design.hLine(c, tk.outline_variant);
        self.viewImage(c, sys, env, image, state_key, hash, idle);
    }
    return is_told;
}

fn viewImage(self: *PackEditor, c: *ui.Context, sys: design.System, env: Env, image: Emotes.Image, state_key: Text, pack: u64, idle: bool) void {
    const tk = sys.tokens;
    const hash = std.hash.Wyhash.hash(pack, image.shortcode);
    ui.key(c, c.print("image:{x}", .{hash}));
    const column = ui.div(c).column().wFull().gap(8);
    defer column.end();
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        const box = ui.div(c).size(36, 36).center();
        const rect = c.rects.get(c.node(box.index).id);
        if (rect == null) c.frameIn(0);
        const seen = if (rect) |r| r.y < c.size.h and r.y + r.h > 0 else false;
        const has_picture = if (sys.pictures) |pictures| pictures.emote(c, image.url, 36, 36, seen) else false;
        if (!has_picture) design.icon(c, .image, 18, tk.on_surface_variant);
        box.end();
        const texts = ui.div(c).column().w(0).grow().minW(0).gap(2);
        ui.text(c, c.print(":{s}:", .{image.shortcode}), .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        if (image.emoji and image.sticker) ui.text(c, usageNames(sys)[0], .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        texts.end();
        if (env.canChange()) {
            if (design.iconButton(c, "image-edit", .edit, false, sys, sys.fmt(c, "Change {s}", .{image.shortcode}))) {
                self.openForm(c, .{ .picture = hash }, image.shortcode);
                self.usage = usageOf(image);
            }
            if (design.iconButton(c, "image-remove", .trash, false, sys, sys.fmt(c, "Remove {s}", .{image.shortcode}))) self.openForm(c, .{ .removal = hash }, "");
        }
    }
    if (std.meta.eql(self.form, .{ .picture = hash })) {
        const enter = sys.field(c, &self.name, sys.t("Shortcode"), "", false);
        ui.key(c, "image-usage");
        _ = design.segmented(c, sys, &usageNames(sys), &self.usage);
        const name = std.mem.trim(u8, self.name.text(), ": \t\r\n");
        const is_valid = Emotes.isShortcode(name);
        if (!is_valid) ui.text(c, sys.t("A shortcode is short, and has no spaces or colons."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
        if (self.formButtons(c, sys, idle and is_valid, enter)) {
            self.next_tab = if (self.usage == 0) null else if (self.usage == 1) .emojis else .stickers;
            self.send(env, state_key, pack, .{
                .update = .{
                    .shortcode = image.shortcode,
                    .name = name,
                    // What it is for by the rest of the pack stays so.
                    .usage = if (self.usage == usageOf(image)) null else usages[self.usage],
                },
            });
        }
        self.viewNotice(c, sys);
    } else if (std.meta.eql(self.form, .{ .removal = hash })) {
        ui.text(c, sys.fmt(c, "Remove :{s}: from the pack? Messages that were sent with it keep it.", .{image.shortcode}), .{ .size = sys.size(.label), .wrap = true });
        const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
        if (ui.button(c, sys.t("Remove"), .{ .variant = .danger, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked) self.send(env, state_key, pack, .{ .remove = image.shortcode });
        if (ui.button(c, sys.t("Keep"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) self.form = .none;
        row.end();
        self.viewNotice(c, sys);
    }
}

/// True once the user saves.
fn formButtons(self: *PackEditor, c: *ui.Context, sys: design.System, enabled: bool, enter: bool) bool {
    const row = ui.div(c).row().wFull().gap(6).wrapRows(6);
    defer row.end();
    const pressed = ui.button(c, sys.t("Save"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !enabled }).clicked;
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) self.form = .none;
    return enabled and (pressed or enter);
}

fn send(self: *PackEditor, env: Env, state_key: Text, pack: u64, edit: @FieldType(PackChange, "edit")) void {
    self.quiet(pack);
    self.submit(env.worker, .{ .room_id = env.room_id, .state_key = state_key, .edit = edit });
}

fn pick(self: *PackEditor, worker: *Inbox.Worker, room_id: ?Text, state_key: Text, pack_name: ?Text, at: u64) void {
    const picked = nanoui.dialog.open(gpa, .{ .title = i18n.mark("Choose pictures"), .files = true, .multiple = true }) catch {
        self.quiet(at);
        return self.say(true, i18n.mark("The dialog to open files is not available on this system."), .{});
    };
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    self.add(worker, room_id, state_key, pack_name, paths);
}
