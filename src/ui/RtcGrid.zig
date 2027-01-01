//! The people in a call, and the buttons for it. Only the tiles that are on the screen get pictures.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const contracts = @import("../calls/RtcContracts.zig");
const badge = @import("RtcRoomBadge.zig");
const Avatars = @import("Avatars.zig");
const RtcLobby = @import("RtcLobby.zig");
const RtcSession = @import("../calls/RtcSession.zig");
const RtcGrid = @This();
const FrameLease = contracts.FrameLease;
const MediaEngine = contracts.MediaEngine;
const Text = []const u8;
const gpa = std.heap.c_allocator;

const gap: f32 = 8;
const max_per_page = 16;

/// The newest picture of each track that is shown. The renderer borrows a picture until the frame is painted,
/// so an old one is only given back with the next frame.
pub const Pictures = struct {
    const Picture = struct { track: MediaEngine.TrackId, lease: FrameLease, shown: bool = true };

    current: std.ArrayList(Picture) = .empty,
    old: std.ArrayList(FrameLease) = .empty,

    /// Before the first `draw` of a frame.
    pub fn begin(self: *Pictures) void {
        for (self.old.items) |*lease| lease.release();
        self.old.clearRetainingCapacity();
        var index: usize = 0;
        while (index < self.current.items.len) {
            const picture = &self.current.items[index];
            if (picture.shown) {
                picture.shown = false;
                index += 1;
            } else {
                picture.lease.release();
                _ = self.current.swapRemove(index);
            }
        }
    }

    /// Gives all of them back. No frame may be painted with them any more.
    pub fn release(self: *Pictures) void {
        for (self.old.items) |*lease| lease.release();
        for (self.current.items) |*picture| picture.lease.release();
        self.old.clearRetainingCapacity();
        self.current.clearRetainingCapacity();
    }

    pub fn deinit(self: *Pictures) void {
        self.release();
        self.old.deinit(gpa);
        self.current.deinit(gpa);
        self.* = .{};
    }

    /// False while there is no picture yet.
    pub fn draw(self: *Pictures, c: *ui.Context, engine: MediaEngine, track: MediaEngine.TrackId, box: ui.Size) bool {
        const found: ?*Picture = for (self.current.items) |*picture| {
            if (picture.track == track) break picture;
        } else null;
        if (engine.acquire(track)) |lease| {
            var fresh = lease;
            if (found) |picture| {
                self.old.append(gpa, picture.lease) catch {
                    fresh.release();
                    return contracts.VideoTile.draw(c, picture.lease, box);
                };
                picture.lease = fresh;
                picture.shown = true;
            } else self.current.append(gpa, .{ .track = track, .lease = fresh }) catch {
                fresh.release();
                return false;
            };
            return contracts.VideoTile.draw(c, fresh, box);
        }
        const picture = found orelse return false;
        picture.shown = true;
        return contracts.VideoTile.draw(c, picture.lease, box);
    }
};

/// Who is marked as speaking. A cough does not take it from someone who talks, and a breath does not end it.
pub const Speaker = struct {
    const take_over_ms = 800;
    const hold_ms = 2_000;

    current: ?u64 = null,
    heard_ms: u64 = 0,
    rival: ?u64 = null,
    rival_since_ms: u64 = 0,

    /// `loudest` is null while it is quiet.
    pub fn update(self: *Speaker, loudest: ?u64, now_ms: u64) ?u64 {
        if (self.current != null and now_ms -| self.heard_ms >= hold_ms) self.current = null;
        const who = loudest orelse {
            self.rival = null;
            return self.current;
        };
        if (self.current == null or self.current.? == who) {
            self.current = who;
            self.heard_ms = now_ms;
            self.rival = null;
        } else if (self.rival != who) {
            self.rival = who;
            self.rival_since_ms = now_ms;
        } else if (now_ms -| self.rival_since_ms >= take_over_ms) {
            self.current = who;
            self.heard_ms = now_ms;
            self.rival = null;
        }
        return self.current;
    }
};

pub const Layout = struct {
    columns: usize,
    rows: usize,

    pub fn capacity(self: Layout) usize {
        return self.columns * self.rows;
    }

    /// The largest tiles that show everyone, but none that are too small to see something.
    pub fn of(count: usize, box: ui.Size) Layout {
        const min_w: f32 = 150;
        const min_h: f32 = 110;
        const most_columns: usize = @trunc(std.math.clamp((box.w + gap) / (min_w + gap), 1, 4));
        const most_rows: usize = @trunc(std.math.clamp((box.h + gap) / (min_h + gap), 1, 4));
        var best: Layout = .{ .columns = most_columns, .rows = most_rows };
        var best_area: f32 = 0;
        for (1..most_columns + 1) |columns| {
            const rows = std.math.divCeil(usize, @max(1, count), columns) catch unreachable;
            if (rows > most_rows) continue;
            const w = (box.w - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns));
            const h = (box.h - gap * @as(f32, @floatFromInt(rows - 1))) / @as(f32, @floatFromInt(rows));
            // As a picture of 16:9 sees it.
            const seen = @min(w, h * 16 / 9);
            if (seen * seen > best_area) {
                best_area = seen * seen;
                best = .{ .columns = columns, .rows = rows };
            }
        }
        return best;
    }
};

const Tile = struct {
    /// Stays the same while the others come and go.
    key: Text,
    user_id: Text,
    is_local: bool = false,
    is_muted: bool = false,
    is_speaking: bool = false,
    is_screen: bool = false,
    track: ?MediaEngine.TrackId = null,
    /// The place in `session.participants`.
    participant: ?usize = null,
};

page: usize = 0,
speaker: Speaker = .{},
show_devices: bool = false,
devices: RtcLobby = .{},

/// `avatars` has the pictures of the shown room. Without it, everybody has an initial.
pub fn view(self: *RtcGrid, c: *ui.Context, sys: design.System, session: *RtcSession, pictures: *Pictures, avatars: ?*Avatars, now_ms: u64) void {
    ui.key(c, "rtc-grid");
    const page = ui.div(c).column().wFull().grow().p(gap).gap(gap);
    defer page.end();
    if (session.machine.state == .reconnecting) RtcLobby.note(c, sys, "rtc-reconnecting", .wifi_off, sys.t("The connection was lost. Reconnecting…"), .warning);
    if (session.hasStranger(now_ms)) RtcLobby.note(c, sys, "rtc-stranger", .warning, sys.t("Someone is connected to the call server who is not in this call. Zatrix does not play or show what they send, but they may hear you."), .danger);
    if (session.elsewhere() > 0) RtcLobby.note(c, sys, "rtc-elsewhere", .warning, sys.fmt(c, "{d} in this call use another call server. You cannot hear each other.", .{session.elsewhere()}), .warning);
    if (session.notice) |notice| RtcLobby.note(c, sys, "rtc-notice", .warning, sys.tr(notice.text()), .warning);
    self.viewTiles(c, sys, session, pictures, avatars, now_ms) catch {};
    if (self.show_devices) {
        const panel = ui.div(c).column().wFull().itemsCenter();
        defer panel.end();
        const inner = ui.div(c).column().wFull().maxW(420);
        defer inner.end();
        self.devices.viewDevices(c, sys, session);
    }
    self.viewControls(c, sys, session, now_ms);
}

pub fn activeSpeaker(self: *RtcGrid, c: *ui.Context, session: *const RtcSession, now_ms: u64) ?u64 {
    var loudest: ?u64 = null;
    var level: u8 = 0;
    for (session.participants.items) |participant| if (participant.user_id != null and participant.level > level) {
        level = participant.level;
        loudest = std.hash.Wyhash.hash(0, participant.identity);
    };
    const speaking = self.speaker.update(loudest, now_ms);
    // The highlight moves on by itself, also when nothing else does.
    if (speaking != null) c.frameIn(0.2);
    return speaking;
}

fn viewTiles(self: *RtcGrid, c: *ui.Context, sys: design.System, session: *RtcSession, pictures: *Pictures, avatars: ?*Avatars, now_ms: u64) !void {
    const a = c.alloc();
    var people: std.ArrayList(Tile) = .empty;
    var screens: std.ArrayList(Tile) = .empty;
    try people.append(a, .{ .key = "rtc-tile:me", .user_id = session.user_id, .is_local = true, .is_muted = !session.microphone, .track = session.local.get(.camera) });
    const speaking = self.activeSpeaker(c, session, now_ms);
    for (session.participants.items, 0..) |participant, index| {
        const user_id = participant.user_id orelse continue;
        try people.append(a, .{
            .key = c.print("rtc-tile:{s}", .{participant.identity}),
            .user_id = user_id,
            .is_muted = participant.tracks.get(.microphone) == null,
            .is_speaking = speaking != null and speaking.? == std.hash.Wyhash.hash(0, participant.identity),
            .track = participant.tracks.get(.camera),
            .participant = index,
        });
        if (participant.tracks.get(.screen)) |track| try screens.append(a, .{ .key = c.print("rtc-screen:{s}", .{participant.identity}), .user_id = user_id, .is_screen = true, .track = track, .participant = index });
    }
    session.clearVisible();
    ui.key(c, "rtc-tiles");
    const area = ui.div(c).column().wFull().grow().clip();
    defer area.end();
    ui.access.describe(c, area.index, .{ .role = .list, .label = sys.t("People in the call") });
    const rect = c.rects.get(area.id()) orelse {
        // The size is known with the next frame.
        c.changed = true;
        return;
    };
    // Outside of the layout, or tiles of the last size would keep the room from getting smaller.
    const tiles = ui.div(c).absolute().offset(0, 0).size(rect.w, rect.h).column().gap(gap);
    defer tiles.end();
    // The page and its buttons share the height.
    const pager_h: f32 = 32 + gap;
    var box: ui.Size = .{ .w = rect.w, .h = rect.h };
    if (screens.items.len > 0) {
        // One screen fills the room, and the people stand in a row under it.
        const strip_h: f32 = @max(72, @min(120, box.h * 0.25));
        self.viewTile(c, sys, session, pictures, avatars, screens.items[0], .{ .w = box.w, .h = @max(80, box.h - strip_h - pager_h - 2 * gap) });
        try people.appendSlice(a, screens.items[1..]);
        // Few fit in the row, so whoever speaks comes first.
        for (people.items, 0..) |tile, index| if (tile.is_speaking) {
            _ = people.orderedRemove(index);
            people.insertAssumeCapacity(0, tile);
            break;
        };
        box.h = strip_h;
        const columns: usize = @trunc(std.math.clamp((box.w + gap) / (120 + gap), 1, 6));
        return self.viewPage(c, sys, session, pictures, avatars, people.items, .{ .columns = columns, .rows = 1 }, box);
    }
    var layout: Layout = .of(people.items.len, box);
    if (people.items.len > @min(layout.capacity(), max_per_page)) {
        box.h -= pager_h;
        layout = .of(people.items.len, box);
    }
    return self.viewPage(c, sys, session, pictures, avatars, people.items, layout, box);
}

fn viewPage(self: *RtcGrid, c: *ui.Context, sys: design.System, session: *RtcSession, pictures: *Pictures, avatars: ?*Avatars, tiles: []const Tile, layout: Layout, box: ui.Size) void {
    const per_page = @min(layout.capacity(), max_per_page);
    const pages = std.math.divCeil(usize, tiles.len, per_page) catch unreachable;
    self.page = @min(self.page, pages - 1);
    const shown = tiles[self.page * per_page .. @min(tiles.len, (self.page + 1) * per_page)];
    const size: ui.Size = .{
        .w = @floor((box.w - gap * @as(f32, @floatFromInt(layout.columns - 1))) / @as(f32, @floatFromInt(layout.columns))),
        .h = @floor((box.h - gap * @as(f32, @floatFromInt(layout.rows - 1))) / @as(f32, @floatFromInt(layout.rows))),
    };
    var index: usize = 0;
    while (index < shown.len) : (index += layout.columns) {
        const row = ui.div(c).row().wFull().justifyCenter().gap(gap);
        defer row.end();
        for (shown[index..@min(shown.len, index + layout.columns)]) |tile| self.viewTile(c, sys, session, pictures, avatars, tile, size);
    }
    if (pages < 2) return;
    const pager = ui.div(c).row().wFull().h(32).itemsCenter().justifyCenter().gap(8);
    defer pager.end();
    if (design.iconButton(c, "rtc-page-back", .chevron_left, false, sys, sys.t("Previous people")) and self.page > 0) self.page -= 1;
    ui.text(c, sys.fmt(c, "{d} of {d}", .{ self.page + 1, pages }), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    if (design.iconButton(c, "rtc-page-next", .chevron_right, false, sys, sys.t("More people")) and self.page + 1 < pages) self.page += 1;
}

fn viewTile(_: *RtcGrid, c: *ui.Context, sys: design.System, session: *RtcSession, pictures: *Pictures, avatars: ?*Avatars, tile: Tile, size: ui.Size) void {
    if (tile.participant) |index| session.participants.items[index].visible.insert(if (tile.is_screen) .screen else .camera);
    const accent = design.toneColors(sys, .success).solid;
    ui.key(c, tile.key);
    const box = ui.div(c).size(size.w, size.h).rounded(sys.radius_md).bg(sys.tokens.surface_high).border(if (tile.is_speaking) accent else sys.tokens.outline_variant).borderW(if (tile.is_speaking) 2 else 1).clip().center();
    defer box.end();
    const name = if (tile.is_local) sys.t("You") else design.personName(c, sys.people.members, tile.user_id);
    ui.access.describe(c, box.index, .{ .role = .group, .label = if (tile.is_screen) sys.fmt(c, "Screen of {s}", .{name}) else c.print("{s}{s}{s}", .{ name, if (tile.is_muted) sys.t(", muted") else "", if (tile.is_speaking) sys.t(", speaking") else "" }) });
    const drawn = if (tile.track) |track| pictures.draw(c, session.engine.?, track, size) else false;
    if (!drawn) {
        if (tile.is_screen) design.icon(c, .monitor, 32, sys.tokens.on_surface_variant) else {
            const side = @min(72, @round(@min(size.w, size.h) * 0.5));
            const face = ui.div(c).size(side, side).rounded(side / 2).bg(sys.tokens.surface_low).center();
            defer face.end();
            const initial = c.print("{s}", .{design.clipTo(name, std.unicode.utf8ByteSequenceLength(if (name.len > 0) name[0] else 0) catch 1)});
            if (avatars) |known| known.view(c, face, tile.user_id, initial, side, side / 2, side * 0.4) else ui.text(c, initial, .{ .size = side * 0.4, .weight = .bold });
        }
    }
    const label = ui.div(c).absolute().offset(6, size.h - 28).maxW(size.w - 12).row().itemsCenter().gap(4).px(6).py(3).rounded(sys.radius_sm).bg(sys.tokens.surface_low);
    defer label.end();
    if (tile.is_muted) badge.icon(c, .microphone_off, 12, sys.tokens.on_surface_variant);
    ui.text(c, if (tile.is_screen) sys.fmt(c, "Screen of {s}", .{name}) else name, .{ .size = sys.size(.caption), .weight = .medium, .truncate = .ellipsis });
}

fn viewControls(self: *RtcGrid, c: *ui.Context, sys: design.System, session: *RtcSession, now_ms: u64) void {
    const row = ui.div(c).row().wFull().justifyCenter().itemsCenter().gap(12);
    defer row.end();
    if (badge.microphoneButton(c, sys, "rtc-microphone", session.microphone, 44)) session.setMicrophone(!session.microphone);
    if (badge.button(c, sys, "rtc-camera", .{ .call = if (session.camera) .camera else .camera_off }, if (session.camera) .on else .off, 44, if (session.camera) sys.t("Turn the camera off") else sys.t("Turn the camera on"))) session.setCamera(!session.camera);
    if (badge.button(c, sys, "rtc-share", .{ .app = .monitor }, if (session.sharing) .danger else .on, 44, if (session.sharing) sys.t("Stop sharing the screen") else sys.t("Share the screen"))) session.setSharing(!session.sharing);
    if (badge.button(c, sys, "rtc-devices", .{ .app = .settings }, .on, 44, if (self.show_devices) sys.t("Hide the devices") else sys.t("Choose the devices"))) self.show_devices = !self.show_devices;
    if (badge.button(c, sys, "rtc-leave", .{ .call = .hang_up }, .danger, 44, sys.t("Leave the call"))) session.leave(now_ms);
}
