//! Plays the sounds of the open room, one at a time. Owns the player and the sound device, fetches the
//! clips and shows a player for each. A clip and what comes of it stay in wiped memory.
//!
//! Must not move from the first `begin` until `deinit`.
const std = @import("std");
const builtin = @import("builtin");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const MediaPlayer = @import("../MediaPlayer.zig");
const Sound = @import("../Sound.zig");
const player_view = @import("MediaPlayer.zig");
const MediaFiles = @import("MediaFiles.zig");
const Playback = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Other systems have no decoder for it yet.
const plays_mp4 = builtin.os.tag == .linux;
/// Below this width the controls take two lines.
const narrow = 380;

// Null before the first `begin`.
sound: ?Sound = null,
player: ?MediaPlayer = null,
worker: ?*Inbox.Worker = null,
/// The download of the clip that loads.
fetching: ?u64 = null,
/// What the file of the clip is, as an edit can bring another one.
source: u64 = 0,
/// Where the clip was in the list of files, once that had it.
listed_at: ?i64 = null,
/// Of the last player drawn, for one that comes into view.
width: f32 = narrow,
/// The players of this frame, and whether each has the height of a narrow one.
drawn: std.ArrayList(struct { id: u64, is_narrow: bool }) = .empty,

/// Stops the sound, waits for its helper and leaves nothing in memory. Before the worker goes away.
pub fn deinit(self: *Playback) void {
    if (self.player) |*player| player.deinit();
    self.drawn.deinit(gpa);
    self.* = .{};
}

/// Once at the start of every frame of a session. Sound goes on out of view and in a hidden window.
pub fn begin(self: *Playback, c: *ui.Context, io: std.Io, worker: *Inbox.Worker) void {
    self.worker = worker;
    self.drawn.clearRetainingCapacity();
    if (self.player == null) {
        // No test may open a sound device, and only the real program is a helper.
        self.sound = .{ .io = io, .output = if (builtin.is_test) .silent else .system, .exe = if (builtin.is_test) @import("build_options").helper_exe else null };
        self.player = .{ .io = io, .backend = self.sound.?.backend() };
    }
    const player = &self.player.?;
    player.update(@intCast(@max(0, std.Io.Timestamp.now(io, .awake).nanoseconds)), true, true);
    // Its row may not be there to ask for it.
    if (player.next_frame_s) |seconds| c.frameIn(seconds);
}

/// Only the layout tells how wide a player is.
pub fn afterFrame(self: *Playback, c: *ui.Context) void {
    for (self.drawn.items) |box| if (c.rects.get(box.id)) |rect| if ((rect.w < narrow) != box.is_narrow) return c.frameIn(0);
}

/// Stops a clip whose message was deleted or no longer has that file. One that is only not loaded any
/// more plays on. `files` are the newest ones of the room.
pub fn check(self: *Playback, messages: []const Inbox.Message, files: []const Inbox.Message, files_have_older: bool) void {
    const clip = if (self.player) |*player| player.clip orelse return else return;
    const listed = find(files, clip);
    if (find(messages, clip) orelse listed) |m| if (!self.canPlay(m) or hashOf(m.media.?.source) != self.source) return self.stop();
    if (listed) |m| {
        self.listed_at = m.position;
        return;
    }
    // A deleted message leaves the list of files, maybe before the conversation is read again. So does
    // the oldest one when newer ones arrive.
    const at = self.listed_at orelse return;
    if (files_have_older) for (files) |m| {
        if ((m.position orelse continue) < at) break;
    } else return;
    self.stop();
}

fn find(messages: []const Inbox.Message, clip: u64) ?Inbox.Message {
    return for (messages) |m| {
        if (idOf(m) == clip) break m;
    } else null;
}

/// Forgets the clip, as when the room changes.
pub fn stop(self: *Playback) void {
    const player = if (self.player) |*p| p else return;
    player.stop();
    self.listed_at = null;
    const id = self.fetching orelse return;
    self.fetching = null;
    _ = self.worker.?.cancelAction(player.io, id);
}

fn start(self: *Playback, clip: u64, content: matrix.media_events.MediaContent) void {
    self.stop();
    const player = &self.player.?;
    player.request(clip);
    self.source = hashOf(content.source);
    self.fetching = self.worker.?.submit(.{ .fetch_media = .{ .source = content.source, .for_player = true } }) orelse return player.loadFailed(clip);
}

/// Takes the download of a clip, also one that nobody waits for any more. False for any other action,
/// which the caller keeps.
pub fn complete(self: *Playback, action: *Inbox.Action) bool {
    if (action.request != .fetch_media or !action.request.fetch_media.for_player) return false;
    if (self.fetching != action.id) {
        action.deinit();
        return true;
    }
    self.fetching = null;
    const player = &self.player.?;
    const clip = player.clip.?;
    if (action.outcome.? == .media) {
        player.load(clip, action.arena, action.outcome.?.media.bytes);
    } else {
        player.loadFailed(clip);
        action.deinit();
    }
    return true;
}

/// The same for a message on its way and once it is sent, and after an edit.
fn idOf(m: Inbox.Message) ?u64 {
    return std.hash.Wyhash.hash(0, m.transaction_id orelse m.event_id orelse return null);
}

fn hashOf(source: matrix.media_events.Source) u64 {
    return std.hash.Wyhash.hash(0, switch (source) {
        .plain => |uri| uri.bytes,
        .encrypted => |*file| &file.sha256,
    });
}

/// Whether the message has a sound that may play here. Any other file has a card to save it.
pub fn canPlay(self: *const Playback, m: Inbox.Message) bool {
    const content = m.media orelse return false;
    if (self.player == null or m.redacted or content.msgtype != .audio or idOf(m) == null) return false;
    const info = content.info orelse return hasKnownName(content);
    if ((info.size orelse 0) > MediaPlayer.max_bytes) return false;
    const mime = std.mem.trim(u8, std.mem.sliceTo(info.mimetype orelse return hasKnownName(content), ';'), " ");
    if (std.ascii.eqlIgnoreCase(mime, "application/octet-stream")) return hasKnownName(content);
    if (plays_mp4) for ([_]Text{ "audio/mp4", "audio/x-m4a", "audio/m4a" }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) return true;
    };
    return for ([_]Text{
        "audio/ogg", "application/ogg", "audio/opus", "audio/mpeg",     "audio/mp3",  "audio/x-mp3",
        "audio/wav", "audio/x-wav",     "audio/wave", "audio/vnd.wave", "audio/flac", "audio/x-flac",
    }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) break true;
    } else false;
}

fn hasKnownName(content: matrix.media_events.MediaContent) bool {
    const extension = std.fs.path.extension(content.filename orelse content.body);
    if (plays_mp4 and std.ascii.eqlIgnoreCase(extension, ".m4a")) return true;
    return for ([_]Text{ ".ogg", ".oga", ".opus", ".mp3", ".wav", ".flac" }) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) break true;
    } else false;
}

/// Shows the player of a message that `canPlay`. True if the user wants to save the file.
pub fn view(self: *Playback, c: *ui.Context, sys: design.System, m: Inbox.Message) bool {
    const content = m.media.?;
    const clip = idOf(m).?;
    const player = &self.player.?;
    const now = player.snapshot(clip);
    ui.key(c, c.print("clip:{x}", .{clip}));
    var box = ui.div(c).column().wFull().maxW(420).gap(4);
    defer box.end();
    if (c.rects.get(box.id())) |rect| self.width = rect.w;
    // The same in every state, so that nothing below it moves. An error takes the place of the last line.
    const is_narrow = self.width < narrow;
    _ = box.h(if (is_narrow) 124 else 92);
    self.drawn.append(gpa, .{ .id = box.id(), .is_narrow = is_narrow }) catch {};
    const info = content.info;
    const act = player_view.sound(c, sys, now, .{
        .key = "player",
        .label = content.filename orelse content.body,
        .duration_ms = if (info) |i| i.duration else null,
        .waveform = m.waveform,
        .is_narrow = is_narrow,
    }).action;
    if (now.state != .failed and now.state != .unsupported) {
        var size: [32]u8 = undefined;
        ui.text(c, c.print("{s} · {s}{s}", .{
            if (info) |i| i.mimetype orelse "audio" else "audio",
            MediaFiles.formatBytes(&size, if (info) |i| i.size else null),
            if (content.source == .encrypted) " · E2EE" else "",
        }), .{ .size = 11, .line_height = 14, .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    }
    switch (act) {
        .none, .expand => return false,
        .start => self.start(clip, content),
        .stop => self.stop(),
        .toggle => player.toggle(),
        .seek => |ms| if (player.clip == clip) player.seek(ms),
        .volume => |volume| player.setVolume(volume),
        .mute => |muted| player.setMuted(muted),
        .save => {},
    }
    c.changed = true;
    return act == .save;
}
