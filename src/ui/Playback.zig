//! Plays the sounds and videos of the open room, one at a time. Owns the player and the sound device,
//! fetches the clips and shows a player for each. A clip and what comes of it stay in wiped memory.
//!
//! Must not move from the first `begin` until `deinit`.
const std = @import("std");
const builtin = @import("builtin");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const MediaPlayer = @import("../MediaPlayer.zig");
const Cover = @import("../Cover.zig");
const Sound = @import("../Sound.zig");
const Video = @import("../Video.zig");
const ImageCache = @import("ImageCache.zig");
const zeroing_gpa = @import("../session.zig").zeroing_gpa;
const player_view = @import("MediaPlayer.zig");
const MediaFiles = @import("MediaFiles.zig");
const Playback = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Whether the system can have a decoder for MP4 files, and for WebM files.
const plays_mp4 = switch (builtin.os.tag) {
    .linux, .macos, .windows => true,
    else => false,
};
const plays_webm = builtin.os.tag == .linux;
/// Below this width the controls take two lines.
const narrow = 380;

/// What the user chose for a clip. Any other one plays as it is.
const Level = struct { volume: f32 = 1, muted: bool = false };

/// By clip, as each has its own.
levels: std.AutoHashMapUnmanaged(u64, Level) = .empty,
/// The button whose volume is open. A clip can be shown twice.
volume_at: ?u64 = null,
// Null before the first `begin`.
sound: ?Sound = null,
player: ?MediaPlayer = null,
video: ?Video = null,
/// What videos play with. Sounds have the one of the player.
videos: MediaPlayer.MediaBackend = .unsupported,
worker: ?*Inbox.Worker = null,
/// The download of the clip that loads.
fetching: ?u64 = null,
/// What the file of the clip is, as an edit can bring another one.
source: u64 = 0,
/// Where the clip was in the list of files, once that had it.
listed_at: ?i64 = null,
/// Holds `playing`. An encrypted source has the key of its file.
arena: std.heap.ArenaAllocator = .init(zeroing_gpa),
/// What the file is, as its message may not be loaded any more.
playing: ?Playing = null,
/// The video fills the window.
expanded: bool = false,
/// Whether the video was in the window in this frame, and in the last one.
seen: bool = false,
was_seen: bool = false,
/// The largest room that this frame has for its picture. A clip can be shown twice.
room: ui.Size = .{ .w = 0, .h = 0 },
/// Of the last player drawn, for one that comes into view.
width: f32 = narrow,
/// The same for videos. Null before the first.
video_width: ?f32 = null,
/// The players of this frame, and what the height of each follows from.
drawn: std.ArrayList(struct { id: u64, is_narrow: bool = false, video_width: ?f32 = null }) = .empty,
/// Has the pictures to show before a video plays. Not owned.
posters: ?*ImageCache = null,
/// The videos of this frame without theirs, for the owner to fetch. Borrowed for the frame.
missing: std.ArrayList(Missing) = .empty,
/// The covers to make, one after the other from the first on.
covers: std.ArrayList(*CoverJob) = .empty,
/// How long the videos are whose message does not say it, by clip source.
lengths: std.AutoHashMapUnmanaged(u64, u64) = .empty,
/// A call has the speaker.
is_blocked: bool = false,
/// The user wanted to play something meanwhile.
was_refused: bool = false,

pub const Missing = struct { content: matrix.media_events.MediaContent, in_view: bool };
const Playing = struct { source: matrix.media_events.Source, label: Text, is_video: bool };

/// A video without a thumbnail has to be loaded for one, which a larger one is not worth.
pub const max_cover_bytes = 16 * 1024 * 1024;
const cover_prefix = "cover:";

/// Makes a cover on its own thread. The action holds the video.
const CoverJob = struct {
    io: std.Io,
    action: Inbox.Action,
    key: []u8,
    thread: ?std.Thread = null,
    cancel: MediaPlayer.MediaBackend.Cancel = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: ?Cover = null,

    fn run(self: *CoverJob) void {
        self.result = Cover.make(zeroing_gpa, self.io, self.action.outcome.?.media.bytes, &self.cancel) catch null;
        self.done.store(true, .release);
    }

    fn deinit(self: *CoverJob) void {
        self.cancel.store(true, .release);
        if (self.thread) |thread| thread.join();
        if (self.result) |cover| zeroing_gpa.free(cover.png);
        self.action.deinit();
        gpa.free(self.key);
        gpa.destroy(self);
    }
};

/// Stops the sound, waits for its helper and leaves nothing in memory. Before the worker goes away.
pub fn deinit(self: *Playback) void {
    if (self.player) |*player| player.deinit();
    for (self.covers.items) |job| job.cancel.store(true, .release);
    for (self.covers.items) |job| job.deinit();
    self.covers.deinit(gpa);
    self.lengths.deinit(gpa);
    self.drawn.deinit(gpa);
    self.levels.deinit(gpa);
    self.missing.deinit(gpa);
    self.arena.deinit();
    self.* = .{};
}

/// Once at the start of every frame of a session. Sound goes on out of view and in a hidden window,
/// also that of a video. A hidden window has no frames, so it takes none of the video either.
pub fn begin(self: *Playback, c: *ui.Context, io: std.Io, worker: *Inbox.Worker) void {
    self.worker = worker;
    self.drawn.clearRetainingCapacity();
    self.missing.clearRetainingCapacity();
    if (self.player == null) {
        // No test may open a sound device, and only the real program is a helper.
        self.sound = .{ .io = io, .output = if (builtin.is_test) .silent else .system, .exe = if (builtin.is_test) Sound.test_helper orelse "" else null };
        self.player = .{ .io = io, .backend = self.sound.?.backend() };
        self.video = .{ .sound = &self.sound.?, .exe = self.sound.?.exe };
        self.videos = self.video.?.backend();
    }
    self.takeCovers(c);
    const player = &self.player.?;
    if (self.room.w > 0) player.setFrameSize(pixels(c, self.room.w), pixels(c, self.room.h));
    self.room = .{ .w = 0, .h = 0 };
    const is_video = if (self.playing) |playing| playing.is_video else false;
    player.update(@intCast(@max(0, std.Io.Timestamp.now(io, .awake).nanoseconds)), !is_video or self.seen, true);
    self.was_seen = self.seen;
    self.seen = false;
    // Its row may not be there to ask for it.
    if (player.next_frame_s) |seconds| c.frameIn(seconds);
}

fn takeCovers(self: *Playback, c: *ui.Context) void {
    while (self.covers.items.len > 0) {
        const job = self.covers.items[0];
        if (job.thread == null) job.thread = std.Thread.spawn(.{}, CoverJob.run, .{job}) catch null;
        if (job.thread != null and !job.done.load(.acquire)) return c.frameIn(0.05);
        if (self.posters) |cache| if (job.result) |cover| {
            if (!cache.put(job.key, cover.png, "image/png")) cache.putBroken(job.key);
            if (cover.duration_ms) |ms| self.lengths.put(gpa, hashOf(job.action.request.fetch_media.source), ms) catch {};
        } else cache.putBroken(job.key);
        _ = self.covers.orderedRemove(0);
        job.deinit();
        c.changed = true;
    }
}

/// Whether what was loaded under this key is a video to take the cover from.
pub fn isForCover(key: Text) bool {
    return std.mem.startsWith(u8, key, cover_prefix);
}

/// Takes the action that loaded the video.
pub fn makeCover(self: *Playback, io: std.Io, key: Text, action: Inbox.Action) void {
    var owned = action;
    const job = gpa.create(CoverJob) catch return owned.deinit();
    job.* = .{ .io = io, .action = owned, .key = gpa.dupe(u8, key) catch {
        gpa.destroy(job);
        return owned.deinit();
    } };
    self.covers.append(gpa, job) catch job.deinit();
}

fn pixels(c: *const ui.Context, points: f32) u16 {
    return @intFromFloat(std.math.clamp(@ceil(points * c.scale), 1, (MediaPlayer.MediaBackend.Wanted{}).width));
}

/// Only the layout tells how wide a player is.
pub fn afterFrame(self: *Playback, c: *ui.Context) void {
    // Its player is not in view any more, so Escape is not for it.
    if (self.volume_at) |id| if (!player_view.isInView(c, id)) {
        self.volume_at = null;
        c.frameIn(0);
    };
    for (self.drawn.items) |box| if (c.rects.get(box.id)) |rect| {
        if (if (box.video_width) |w| rect.w != w else (rect.w < narrow) != box.is_narrow) return c.frameIn(0);
    };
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
    self.expanded = false;
    self.playing = null;
    _ = self.arena.reset(.free_all);
    const id = self.fetching orelse return;
    self.fetching = null;
    _ = self.worker.?.cancelAction(player.io, id);
}

fn start(self: *Playback, clip: u64, content: matrix.media_events.MediaContent) void {
    if (self.is_blocked) {
        self.was_refused = true;
        return;
    }
    self.stop();
    const a = self.arena.allocator();
    self.playing = .{
        .source = Inbox.Action.clone(a, content.source) catch return,
        .label = a.dupe(u8, content.filename orelse content.body) catch return,
        .is_video = content.msgtype == .video,
    };
    self.source = hashOf(content.source);
    self.seen = true;
    self.fetch(clip);
}

fn fetch(self: *Playback, clip: u64) void {
    const player = &self.player.?;
    player.request(clip);
    const level = self.levels.get(clip) orelse Level{};
    player.setVolume(level.volume);
    player.setMuted(level.muted);
    self.fetching = self.worker.?.submit(.{ .fetch_media = .{ .source = self.playing.?.source, .for_player = true } }) orelse return player.loadFailed(clip);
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
        const is_video = if (self.playing) |playing| playing.is_video else false;
        player.loadWith(if (is_video) self.videos else player.backend, clip, action.arena, action.outcome.?.media.bytes);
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

/// Whether the message has a sound or a video that may play here. Any other file has a card to save it.
pub fn canPlay(self: *const Playback, m: Inbox.Message) bool {
    const content = m.media orelse return false;
    if (self.player == null or m.redacted or idOf(m) == null) return false;
    const is_video = content.msgtype == .video;
    if (!is_video and content.msgtype != .audio or is_video and !plays_mp4) return false;
    const info = content.info orelse return hasKnownName(content);
    if ((info.size orelse 0) > MediaPlayer.max_bytes) return false;
    const mime = std.mem.trim(u8, std.mem.sliceTo(info.mimetype orelse return hasKnownName(content), ';'), " ");
    if (std.ascii.eqlIgnoreCase(mime, "application/octet-stream")) return hasKnownName(content);
    if (is_video) return for ([_]Text{ "video/mp4", "video/quicktime", "video/x-m4v" }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) break true;
    } else plays_webm and std.ascii.eqlIgnoreCase(mime, "video/webm");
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
    if (content.msgtype == .video) return for ([_]Text{ ".mp4", ".mov", ".m4v" }) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) break true;
    } else plays_webm and std.ascii.eqlIgnoreCase(extension, ".webm");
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
    var now = self.snapshot(clip);
    const info = content.info;
    const is_video = content.msgtype == .video;
    const largest = sys.chat.pictureBox();
    ui.key(c, c.print("clip:{x}", .{clip}));
    var box = ui.div(c).column().wFull().maxW(if (is_video) largest.w else 420).gap(4);
    defer box.end();
    // Its height is the same in every state, so that nothing below it moves. An error takes the place
    // of the last line.
    const act = if (is_video) act: {
        if (c.rects.get(box.id())) |rect| self.video_width = rect.w;
        const width = @min(self.video_width orelse largest.w, largest.w);
        self.drawn.append(gpa, .{ .id = box.id(), .video_width = width }) catch {};
        const max: ui.Size = .{ .w = width, .h = largest.h };
        const claimed: [2]?u64 = if (info) |i| .{ i.w, i.h } else .{ null, null };
        const stage = player_view.reservedBox(claimed[0], claimed[1], max);
        _ = box.h(stage.h + player_view.under_video + 18);
        const is_active = player.clip == clip;
        // The picture is over the window, and no reason to upload it twice.
        if (self.expanded and is_active) now.frame = null;
        var key: [256]u8 = undefined;
        const result = player_view.video(c, sys, now, .{
            .key = "player",
            .label = content.filename orelse content.body,
            .duration_ms = (if (info) |i| i.duration else null) orelse self.lengths.get(hashOf(content.source)),
            .width = claimed[0],
            .height = claimed[1],
            .max = max,
            .poster = self.posterOf(&key, content),
            .volume_at = self.volume_at,
        });
        if (self.posters) |cache| if (posterKey(&key, content)) |k| {
            const cached = if (result.visible) cache.get(k) else cache.peek(k);
            if (cached == null) self.missing.append(gpa, .{ .content = content, .in_view = result.visible }) catch {};
        };
        if (is_active and result.visible) {
            self.see(c);
            if (!self.expanded) self.room = .{ .w = @max(self.room.w, stage.w), .h = @max(self.room.h, stage.h) };
        }
        break :act result.action;
    } else act: {
        if (c.rects.get(box.id())) |rect| self.width = rect.w;
        const is_narrow = self.width < narrow;
        _ = box.h(if (is_narrow) 124 else 92);
        self.drawn.append(gpa, .{ .id = box.id(), .is_narrow = is_narrow }) catch {};
        break :act player_view.sound(c, sys, now, .{
            .key = "player",
            .label = content.filename orelse content.body,
            .duration_ms = if (info) |i| i.duration else null,
            .waveform = m.waveform,
            .is_narrow = is_narrow,
        }).action;
    };
    if (now.state != .failed and now.state != .unsupported) {
        var size: [32]u8 = undefined;
        const about = ui.div(c).row().wFull().itemsCenter().gap(4);
        defer about.end();
        ui.text(c, c.print("{s} · {s}", .{
            if (info) |i| i.mimetype orelse @tagName(content.msgtype) else @tagName(content.msgtype),
            MediaFiles.formatBytes(&size, if (info) |i| i.size else null),
        }), .{ .size = sys.size(.caption), .line_height = 14, .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    }
    if (act == .none) return false;
    c.changed = true;
    if (act == .start or act == .expand and player.clip != clip) self.start(clip, content);
    if (act == .expand) {
        // The field that had it must not get what is typed now.
        c.focus = 0;
        self.volume_at = null;
        self.expanded = player.clip == clip;
    }
    return self.apply(clip, act);
}

/// Shows the player of a voice message that is not sent yet. `id` tells these apart.
pub fn viewOwn(self: *Playback, c: *ui.Context, sys: design.System, id: u64, bytes: Text, duration_ms: u64, waveform: player_view.Waveform) void {
    const clip = ownClip(id);
    const player = &(self.player orelse return);
    ui.key(c, c.print("own-clip:{d}", .{id}));
    const box = ui.div(c).column().grow().minW(0).maxW(420);
    defer box.end();
    const is_narrow = if (c.rects.get(box.id())) |rect| rect.w < narrow else false;
    self.drawn.append(gpa, .{ .id = box.id(), .is_narrow = is_narrow }) catch {};
    const act = player_view.sound(c, sys, self.snapshot(clip), .{
        .key = "player",
        .label = "Voice message",
        .duration_ms = duration_ms,
        .waveform = waveform,
        .is_narrow = is_narrow,
        .can_save = false,
    }).action;
    if (act == .none) return;
    c.changed = true;
    if (act == .start) {
        self.stop();
        // The player wipes its copy.
        var arena: std.heap.ArenaAllocator = .init(zeroing_gpa);
        const copy = arena.allocator().dupe(u8, bytes) catch return arena.deinit();
        player.request(clip);
        const level = self.levels.get(clip) orelse Level{};
        player.setVolume(level.volume);
        player.setMuted(level.muted);
        player.loadWith(player.backend, clip, arena, copy);
    }
    _ = self.apply(clip, act);
}

pub fn stopOwn(self: *Playback, id: u64) void {
    const player = if (self.player) |*p| p else return;
    if (player.clip == ownClip(id)) self.stop();
}

fn ownClip(id: u64) u64 {
    return std.hash.Wyhash.hash(1, std.mem.asBytes(&id));
}

fn snapshot(self: *const Playback, clip: u64) MediaPlayer.Snapshot {
    var now = self.player.?.snapshot(clip);
    const level = self.levels.get(clip) orelse Level{};
    now.volume = level.volume;
    now.muted = level.muted;
    return now;
}

fn levelOf(self: *Playback, clip: u64) ?*Level {
    const entry = self.levels.getOrPutValue(gpa, clip, .{}) catch return null;
    return entry.value_ptr;
}

/// True if the user wants to save the file.
fn apply(self: *Playback, clip: u64, act: player_view.Action) bool {
    const player = &self.player.?;
    switch (act) {
        .none, .start, .expand, .save => {},
        .show_volume => |id| self.volume_at = id,
        .stop => self.stop(),
        .toggle => player.toggle(),
        .seek => |ms| if (player.clip == clip) player.seek(ms),
        .volume => |volume| if (self.levelOf(clip)) |level| {
            level.volume = volume;
            if (player.clip == clip) player.setVolume(volume);
        },
        .mute => |muted| if (self.levelOf(clip)) |level| {
            level.muted = muted;
            if (player.clip == clip) player.setMuted(muted);
        },
    }
    return act == .save;
}

/// Its frames are of use, if they were not in the last frame.
fn see(self: *Playback, c: *ui.Context) void {
    self.seen = true;
    if (!self.was_seen) c.frameIn(0);
}

/// Where the picture of a video is in the cache. Null if it gets none.
pub fn posterKey(buffer: []u8, content: matrix.media_events.MediaContent) ?Text {
    if (thumbnailOf(content)) |source| return ImageCache.sourceKey(buffer, source);
    // Of unknown size, it could be any.
    const size = if (content.info) |info| info.size orelse return null else return null;
    if (size > max_cover_bytes) return null;
    @memcpy(buffer[0..cover_prefix.len], cover_prefix);
    const key = ImageCache.sourceKey(buffer[cover_prefix.len..], content.source) orelse return null;
    return buffer[0 .. cover_prefix.len + key.len];
}

/// The thumbnail that comes with a video.
pub fn thumbnailOf(content: matrix.media_events.MediaContent) ?matrix.media_events.Source {
    const info = content.info orelse return null;
    return switch (info.thumbnail_source orelse return null) {
        .plain => |uri| .{ .plain = uri },
        .encrypted => |file| .{ .encrypted = file },
    };
}

fn posterOf(self: *const Playback, buffer: []u8, content: matrix.media_events.MediaContent) ?player_view.Video.Poster {
    const cache = self.posters orelse return null;
    const key = posterKey(buffer, content) orelse return null;
    const bytes = cache.peek(key) orelse return null;
    return if (bytes.len == 0) null else .{ .key = key, .cache = cache };
}

/// Takes the keyboard while a video fills the window. False if none does.
pub fn keys(self: *Playback, c: *ui.Context) bool {
    if (self.volume_at) |id| if (c.shortcut(.{ .key = ui.Shortcut.escape })) {
        self.volume_at = null;
        c.focusId(id);
    };
    if (!self.expanded) return false;
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) self.shrink(c);
    // Space presses a focused button.
    if (c.input.chars.len > 0 and c.input.chars[0] > ' ') c.input.chars = "";
    return true;
}

/// Plays on in the timeline.
pub fn shrink(self: *Playback, c: *ui.Context) void {
    if (!self.expanded) return;
    self.expanded = false;
    c.changed = true;
}

/// Draws the video over the window, if it is expanded. True if the user wants to save `playing`.
pub fn viewExpanded(self: *Playback, c: *ui.Context, sys: design.System) bool {
    if (!self.expanded) return false;
    const player = &self.player.?;
    const clip = player.clip.?;
    const act = player_view.fullWindow(c, sys, self.snapshot(clip), self.playing.?.label, self.volume_at, &self.room);
    self.see(c);
    if (act == .none) return false;
    c.changed = true;
    if (act == .start) self.fetch(clip);
    if (act == .expand) self.shrink(c);
    return self.apply(clip, act);
}
