//! Sound in the conversation: from the click over the download to the player, and what ends it.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const MediaPlayer = @import("MediaPlayer.zig");
const Playback = @import("ui/Playback.zig");
const Sound = @import("Sound.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const flows = @import("relations_test.zig");
const encryption = @import("encryption_test.zig");
const App = flows.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const voice = @embedFile("testdata/mono.ogg");
const count_mp4 = @embedFile("testdata/count.mp4");

fn playbackOf(app: *App) *Playback {
    return &app.state.workspace.playback;
}

/// Signs in with a player that needs neither a decoder nor a helper.
fn start(app: *App, fake: *MediaPlayer.Fake, width: f32) !void {
    fake.* = .{ .info = .{ .has_audio = true, .duration_ms = 10_000 }, .length_ms = 10_000 };
    try app.start(width);
    playbackOf(app).player.?.backend = fake.backend();
    playbackOf(app).videos = fake.backend();
}

/// The same for videos, which last a second.
fn startVideo(app: *App, fake: *MediaPlayer.Fake, width: f32) !void {
    try start(app, fake, width);
    fake.info = .{ .has_audio = true, .has_video = true, .duration_ms = 1000 };
    fake.length_ms = 1000;
}

fn sendVideo(app: *App, name: Text, info: Text) !void {
    try app.hub.receiveMessage(flows.plain, flows.bob, try std.fmt.allocPrint(app.hub.arena.allocator(),
        \\{{"msgtype":"m.video","body":"{s}","url":"{s}","info":{{"mimetype":"video/mp4","w":1920,"h":1080{s}}}}}
    , .{ name, try app.hub.addMedia(count_mp4), info }));
}

fn sendSound(app: *App, room: Text, name: Text, mime: Text, extra: Text) !Text {
    return sendFile(app, room, voice, name, mime, extra);
}

fn sendFile(app: *App, room: Text, bytes: Text, name: Text, mime: Text, extra: Text) !Text {
    const a = app.hub.arena.allocator();
    const uri = try app.hub.addMedia(bytes);
    try app.hub.receiveMessage(room, flows.bob, try std.fmt.allocPrint(a,
        \\{{"msgtype":"m.audio","body":"{s}","url":"{s}","info":{{"mimetype":"{s}","size":{d},"duration":10000}}{s}}}
    , .{ name, uri, mime, bytes.len, extra }));
    return uri;
}

pub fn press(t: *ui.Tester, label: Text) !void {
    // What is behind a video over the window cannot be reached.
    for ([_]bool{ true, false }) |reachable| for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) {
        const rect = t.ctx.rects.get(item.id) orelse continue;
        if (reachable and !t.ctx.wasFocusable(item.id)) continue;
        t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        t.ctx.changed = true;
        return t.settle(0.05);
    };
    std.debug.print("no control: {s}\n", .{label});
    return error.MissingControl;
}

/// The control with this name that is the `n`th from the top.
fn nth(t: *ui.Tester, label: Text, n: usize) ?u64 {
    var left = n;
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) {
        if (left == 0) return item.id;
        left -= 1;
    };
    return null;
}

fn pressNth(t: *ui.Tester, label: Text, n: usize) !void {
    const rect = t.ctx.rects.get(nth(t, label, n) orelse return error.MissingControl).?;
    t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
    t.ctx.changed = true;
    t.settle(0.05);
}

pub fn has(t: *ui.Tester, label: Text) bool {
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return true;
    return false;
}

pub fn until(app: *App, state: MediaPlayer.State) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const player = &playbackOf(app).player.?;
        if (player.clip) |clip| if (player.snapshot(clip).state == state) return app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    std.debug.print("never {t}\n", .{state});
    return error.Timeout;
}

/// Until no action is on its way, so that a late one had its chance.
fn quiet(app: *App) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const worker = &app.state.workspace.worker;
        if (!worker.media.isBusy() and !worker.hasPendingActions()) return app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "a sound is fetched by a click, and its controls reach the player" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    _ = try sendSound(&app, flows.plain, "tune.ogg", "audio/ogg; codecs=opus", "");
    try app.waitText("00:00 / 00:10");
    try quiet(&app);
    // Nobody asked for it yet.
    try expectEqual(0, app.hub.count("/media/download/"));
    try press(&app.tester, "Play");
    try until(&app, .playing);
    try expectEqual(1, app.hub.count("/media/download/"));
    // It is no picture, and tells nobody that it came.
    try expectEqual(0, app.state.workspace.image_cache.entries.count());
    try expectEqual(null, app.state.workspace.action_notice);

    fake.audio_ms.store(4000, .release);
    try app.waitText("00:04 / 00:10");
    try expect(app.tester.ctx.frame_in.? <= 0.1);
    try press(&app.tester, "Mute");
    try press(&app.tester, "Unmute");
    try press(&app.tester, "Position");
    // A click in the middle.
    for (0..4000) |_| {
        const at = fake.sought_ms.load(.acquire);
        if (at > 4900 and at < 5100) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try press(&app.tester, "Volume");
    try expect(playbackOf(&app).player.?.volume < 1);
    try press(&app.tester, "Pause");
    try until(&app, .paused);
    try quiet(&app);
    // Nothing plays, so it asks for no frames.
    try expectEqual(null, playbackOf(&app).player.?.next_frame_s);
    try press(&app.tester, "Play");
    try until(&app, .playing);
    fake.audio_ms.store(10_000, .release);
    try until(&app, .ended);
    try expect(has(&app.tester, "Play again"));
    // The worker halts it, a moment later.
    for (0..4000) |_| {
        if (!fake.sounds.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(1, app.hub.count("/media/download/"));
}

test "each clip has its own volume, which it keeps while others play" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    const t = &app.tester;
    _ = try sendSound(&app, flows.plain, "one.ogg", "audio/ogg", "");
    _ = try sendSound(&app, flows.plain, "two.ogg", "audio/ogg", "");
    for (0..4000) |_| {
        t.settle(0.05);
        if (nth(t, "Volume", 1) != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try quiet(&app);
    const player = &playbackOf(&app).player.?;
    try pressNth(t, "Play", 0);
    try until(&app, .playing);
    // The second one, which does not play.
    try pressNth(t, "Volume", 1);
    try pressNth(t, "Mute", 1);
    try expectEqual(1, player.volume);
    try expect(!player.muted);
    try expect(nth(t, "Mute", 0) != null and nth(t, "Mute", 1) == null and nth(t, "Unmute", 0) != null);
    // It starts with its own, and the first one goes back to what it had.
    try pressNth(t, "Play", 0);
    try until(&app, .playing);
    try expect(player.volume < 1 and player.muted);
    try pressNth(t, "Play", 0);
    try until(&app, .playing);
    try expectEqual(1, player.volume);
    try expect(!player.muted);
}

test "a sound plays on out of view and behind other pages, and shows where it is when its row is back" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    _ = try sendSound(&app, flows.plain, "tune.ogg", "audio/ogg", "");
    try app.waitText("00:00 / 00:10");
    try press(&app.tester, "Play");
    try until(&app, .playing);
    for (0..40) |_| try app.hub.receiveMessage(flows.plain, flows.bob, "{\"msgtype\":\"m.text\",\"body\":\"later\\n\\none\\n\\ntwo\"}");
    try app.hub.receiveMessage(flows.plain, flows.bob, "{\"msgtype\":\"m.text\",\"body\":\"the last\"}");
    try app.waitText("the last");
    // A row with the focus stays built, and for one more frame after it lost the focus.
    app.tester.ctx.focus = 0;
    app.frame();
    app.frame();
    try expect(!app.tester.hasText("tune.ogg"));
    app.state.workspace.main_view = .notifications;
    app.tester.ctx.input.window_active = false;
    app.frame();
    fake.audio_ms.store(4000, .release);
    try until(&app, .playing);
    const player = &playbackOf(&app).player.?;
    for (0..4000) |_| {
        if (player.snapshot(player.clip.?).position_ms >= 4000) break;
        try until(&app, .playing);
    } else return error.Timeout;
    try expect(fake.sounds.load(.acquire) and app.tester.ctx.frame_in != null);
    app.state.workspace.main_view = .timeline;
    app.frame();
    app.state.workspace.room_states.getPtr(flows.plain).?.list.scrollToIndex(&app.tester.ctx, 1, 0);
    try app.waitText("00:04 / 00:10");
    try expect(has(&app.tester, "Pause"));
    try expectEqual(1, fake.opens.load(.acquire));
}

test "a video keeps its place from the click to the end, and is not fetched before" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1040);
    defer app.deinit();
    const t = &app.tester;
    try sendVideo(&app, "film.mp4", "");
    try app.hub.receiveMessage(flows.plain, flows.bob, "{\"msgtype\":\"m.text\",\"body\":\"below\"}");
    try app.waitText("below");
    try quiet(&app);
    try expectEqual(0, app.hub.count("/media/download/"));
    const height = t.findText("below").?.y - t.findText("film.mp4").?.y;
    app.hub.hold_media.store(true, .release);
    defer app.hub.hold_media.store(false, .release);
    try press(t, "Play");
    try until(&app, .loading);
    try expectEqual(height, t.findText("below").?.y - t.findText("film.mp4").?.y);
    app.hub.hold_media.store(false, .release);
    try until(&app, .playing);
    try expectEqual(1, t.ctx.textures.items.len);
    try expectEqual(height, t.findText("below").?.y - t.findText("film.mp4").?.y);
    // As large as its place, and not as the video.
    const box = fake.box.load(.acquire);
    try expect(box >> 16 <= 400 * 2 and box & 0xffff <= 300 * 2);
    try press(t, "Pause");
    try until(&app, .paused);
    try quiet(&app);
    try expectEqual(null, playbackOf(&app).player.?.next_frame_s);
    try press(t, "Play");
    fake.audio_ms.store(1000, .release);
    try until(&app, .ended);
    try expectEqual(height, t.findText("below").?.y - t.findText("film.mp4").?.y);
    try expectEqual(1, app.hub.count("/media/download/"));
    fake.refuse = error.Unsupported;
    try app.open(flows.other);
    try app.open(flows.plain);
    try app.waitText("below");
    try press(t, "Play");
    try until(&app, .unsupported);
    try expect(t.containsText("cannot be played here"));
    try expectEqual(height, t.findText("below").?.y - t.findText("film.mp4").?.y);
}

test "the thumbnail of a video comes without a click only where pictures do" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.customization.chat.auto_pictures = false;
    var pixels: [4 * 8 * 8]u8 = @splat(255);
    const png = try ui.png.encode(std.testing.allocator, .{ .bytes = &pixels, .width = 8, .height = 8 });
    defer std.testing.allocator.free(png);
    const uri = try app.hub.addMedia(png);
    try sendVideo(&app, "film.mp4", try std.fmt.allocPrint(app.hub.arena.allocator(), ",\"thumbnail_url\":\"{s}\",\"thumbnail_info\":{{\"mimetype\":\"image/png\",\"size\":{d}}}", .{ uri, png.len }));
    try app.waitText("film.mp4");
    try quiet(&app);
    try expectEqual(0, app.hub.count("/media/download/"));
    ws.customization.chat.auto_pictures = true;
    for (0..4000) |_| {
        app.frame();
        if (ws.image_cache.contains(uri)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try quiet(&app);
    // Only that, once, and nobody is told.
    try expectEqual(1, app.hub.count("/media/download/"));
    try expectEqual(null, ws.action_notice);
    try expect(has(&app.tester, "Play"));
}

test "a small video without a thumbnail gets a cover from its own pictures" {
    _ = try Sound.testSound();
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    ws.customization.chat.auto_pictures = false;
    const size = std.fmt.comptimePrint(",\"size\":{d}", .{count_mp4.len});
    try sendVideo(&app, "film.mp4", size);
    try sendVideo(&app, "large.mp4", std.fmt.comptimePrint(",\"size\":{d}", .{Playback.max_cover_bytes + 1}));
    try app.waitText("large.mp4");
    try quiet(&app);
    try expectEqual(0, app.hub.count("/media/download/"));
    try expect(!app.tester.containsText("0:03"));
    ws.customization.chat.auto_pictures = true;
    for (0..4000) |_| {
        app.frame();
        if (ws.image_cache.entries.count() > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    const cover = ws.image_cache.entries.values()[0].bytes;
    // The system may have no decoder. Then it is not tried again.
    if (cover.len == 0 and !@import("build_options").require_decoders) return error.SkipZigTest;
    try expectEqualStrings("image/png", @import("ui/ImageCache.zig").contentType(cover).?);
    try quiet(&app);
    try expectEqual(1, app.hub.count("/media/download/"));
    try expectEqual(null, ws.action_notice);
    try expectEqual(0, playbackOf(&app).covers.items.len);
    // It tells the length too, which the message does not.
    try expect(app.tester.containsText("0:03"));
    // The player takes the file that is here.
    try press(&app.tester, "Play");
    try until(&app, .playing);
    try expectEqual(1, app.hub.count("/media/download/"));
}

test "a video that is attached goes out with its cover, size and length" {
    _ = try Sound.testSound();
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "film.mp4", .data = count_mp4 });
    const path = try tmp.dir.realPathFileAlloc(io, "film.mp4", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try expect(ws.stageAttachment(io, path));
    // Sent before it is ready, it waits.
    try press(&app.tester, "Send");
    for (0..4000) |_| {
        app.frame();
        if (app.hub.count("/v3/upload") > 0 and app.hub.count("/send/m.room.message/") > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try app.waitText("film.mp4");
    if (app.hub.media.items.len < 2 and !@import("build_options").require_decoders) return error.SkipZigTest;
    try expectEqual(2, app.hub.media.items.len);
    for (0..4000) |_| {
        app.frame();
        for (ws.reader.messages.items) |m| if (m.media) |media| {
            const info = media.info.?;
            try expectEqual([2]?u64{ 128, 96 }, .{ info.w, info.h });
            try std.testing.expectApproxEqAbs(@as(f32, 3000), @as(f32, @floatFromInt(info.duration.?)), 45);
            return expect(info.thumbnail_source != null);
        };
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "a video fills the window and goes back without starting again" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1040);
    defer app.deinit();
    const t = &app.tester;
    const playback = playbackOf(&app);
    try sendVideo(&app, "film.mp4", "");
    try app.waitText("film.mp4");
    try press(t, "Play");
    try until(&app, .playing);
    // Not what the last frame was made for, which can be from before the layout.
    const small = playback.player.?.want.frame.width;
    // Also while paused it becomes sharp.
    try press(t, "Pause");
    try until(&app, .paused);
    // The volume goes with its player, and does not take the next Escape.
    try press(t, "Volume");
    try expect(has(t, "Volume level"));
    app.state.workspace.main_view = .notifications;
    app.frame();
    try expectEqual(null, playback.volume_at);
    app.state.workspace.main_view = .timeline;
    app.frame();
    // So it does when the player only leaves the view.
    try press(t, "Volume");
    try expect(playback.volume_at != null);
    t.ctx.size.h = 1;
    playback.afterFrame(&t.ctx);
    try expectEqual(null, playback.volume_at);
    t.ctx.size.h = 1400;
    app.frame();
    try press(t, "Expand video");
    try expect(has(t, "Close (Escape)"));
    for (0..4000) |_| {
        app.frame();
        if (fake.box.load(.acquire) >> 16 > small) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    const seeks = fake.seeks.load(.acquire);
    for (0..10) |_| app.frame();
    try expectEqual(seeks, fake.seeks.load(.acquire));
    // All of it with the keyboard, and nothing behind it.
    for ([_]Text{ "Close (Escape)", "Position", "Volume" }) |label| {
        const id = for (t.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, label) and t.ctx.wasFocusable(item.id)) break item.id;
        } else return error.NotFocusable;
        const rect = t.ctx.rects.get(id).?;
        try expect(rect.x >= 0 and rect.x + rect.w <= t.ctx.size.w and rect.y + rect.h <= t.ctx.size.h);
    }
    // Its volume is over it, and Escape closes that first.
    try press(t, "Volume");
    try press(t, "Volume level");
    try std.testing.expectApproxEqAbs(0.5, playback.player.?.volume, 0.05);
    try expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    app.frame();
    try expect(playback.expanded and !has(t, "Volume level"));
    // Uploaded once, and what is typed goes nowhere.
    try expectEqual(1, t.ctx.textures.items.len);
    t.typeText("hello");
    app.frame();
    try expectEqualStrings("", app.draft(flows.plain).text());
    try expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    app.frame();
    try expect(!playback.expanded and !has(t, "Close (Escape)") and has(t, "Expand video"));
    try expectEqual(1, fake.opens.load(.acquire));

    // From a clip that was not played yet, and gone with the room.
    playback.stop();
    app.frame();
    try press(t, "Expand video");
    try until(&app, .playing);
    try expect(playback.expanded);
    try app.open(flows.other);
    try expect(!playback.expanded and playback.playing == null);
    try expect(!has(t, "Close (Escape)"));
}

test "a video behind another page is heard, and makes no pictures until it is back" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1040);
    defer app.deinit();
    try sendVideo(&app, "film.mp4", "");
    try app.waitText("film.mp4");
    try press(&app.tester, "Play");
    try until(&app, .playing);
    app.state.workspace.main_view = .notifications;
    for (0..5) |_| app.frame();
    const player = &playbackOf(&app).player.?;
    fake.audio_ms.store(500, .release);
    for (0..4000) |_| {
        try until(&app, .playing);
        if (player.snapshot(player.clip.?).position_ms == 500) break;
    } else return error.Timeout;
    try expect(fake.sounds.load(.acquire));
    const frames = fake.frames.load(.acquire);
    for (0..20) |_| try until(&app, .playing);
    try expectEqual(frames, fake.frames.load(.acquire));
    app.state.workspace.main_view = .timeline;
    for (0..4000) |_| {
        try until(&app, .playing);
        if (fake.frames.load(.acquire) > frames) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(1, fake.opens.load(.acquire));
}

test "a clip that comes too late for its room, its player or its session is dropped" {
    for ([_]enum { room, clip, given_up, session }{ .room, .clip, .given_up, .session }) |why| {
        var app: App = undefined;
        var fake: MediaPlayer.Fake = undefined;
        try start(&app, &fake, 1040);
        defer app.deinit();
        _ = try sendSound(&app, flows.plain, "one.ogg", "audio/ogg", "");
        try app.waitText("one.ogg");
        app.hub.hold_media.store(true, .release);
        defer app.hub.hold_media.store(false, .release);
        try press(&app.tester, "Play");
        try until(&app, .loading);
        const first = playbackOf(&app).player.?.clip.?;
        switch (why) {
            .room => try app.open(flows.other),
            .given_up => try press(&app.tester, "Stop loading"),
            .clip => {
                _ = try sendSound(&app, flows.plain, "two.ogg", "audio/ogg", "");
                try app.waitText("two.ogg");
                try press(&app.tester, "Play");
            },
            .session => app.state.workspace.resetSession(io, &app.tester.ctx),
        }
        app.hub.hold_media.store(false, .release);
        if (why == .session) {
            app.frame();
            try expectEqual(0, fake.opens.load(.acquire));
            continue;
        }
        if (why == .clip) try until(&app, .playing);
        try quiet(&app);
        const now = playbackOf(&app).player.?.clip;
        try expect(now != first and (now != null) == (why == .clip));
        try expectEqual(@intFromBool(why == .clip), fake.opens.load(.acquire));
        try expectEqual(0, app.state.workspace.image_cache.entries.count());
        try expectEqual(null, app.state.workspace.action_notice);
    }
}

test "an answer to a request that is no longer the current one does not reach the player" {
    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    var playback: Playback = .{};
    defer playback.deinit();
    var stage: Stage = .{ .playback = &playback, .worker = &worker };
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, stage.uiView(), .{ .width = 500, .height = 300 });
    defer t.deinit();
    const player = &playback.player.?;
    var fake: MediaPlayer.Fake = .{ .info = .{ .has_audio = true } };
    player.backend = fake.backend();
    player.request(7);
    playback.fetching = 2;
    for ([_]u64{ 1, 2 }) |id| {
        var action: Inbox.Action = .{ .id = id, .arena = .init(@import("session.zig").zeroing_gpa), .request = .{ .fetch_media = .{ .source = .{ .plain = try .parse("mxc://test/a") }, .for_player = true } } };
        action.outcome = .{ .media = .{ .bytes = try action.arena.allocator().dupe(u8, "clip"), .content_type = null } };
        try expect(playback.complete(&action));
        try expectEqual(id == 1, player.waiting);
    }
}

test "a room change and a sign-out end the sound, and a failed download can be tried again" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    _ = try sendSound(&app, flows.plain, "tune.ogg", "audio/ogg", "");
    try app.waitText("tune.ogg");
    app.hub.fault = .{ .match = "/media/download/", .status = "404 Not Found", .body = "{\"errcode\":\"M_NOT_FOUND\",\"error\":\"none\"}" };
    try press(&app.tester, "Play");
    try until(&app, .failed);
    try expect(app.tester.hasText("Could not play this file."));
    try expectEqual(null, app.state.workspace.action_notice);
    try press(&app.tester, "Try again");
    try until(&app, .playing);
    try app.open(flows.other);
    try expectEqual(null, playbackOf(&app).player.?.clip);
    try app.open(flows.plain);
    try app.waitText("tune.ogg");
    try expect(has(&app.tester, "Play") and !has(&app.tester, "Pause"));
    try press(&app.tester, "Play");
    try until(&app, .playing);
    app.state.workspace.resetSession(io, &app.tester.ctx);
    // The worker of the player is joined, so nothing of the clip is left.
    try expectEqual(fake.opens.load(.acquire), fake.closes.load(.acquire));
    try expectEqual(null, playbackOf(&app).player);
}

test "deleting the message that plays stops it" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    _ = try sendSound(&app, flows.plain, "tune.ogg", "audio/ogg", "");
    try app.waitText("tune.ogg");
    try press(&app.tester, "Play");
    try until(&app, .playing);
    try app.hub.receive(flows.plain, flows.bob, "m.room.redaction", "{\"redacts\":\"$event1\"}");
    try app.waitText("Message deleted");
    try expectEqual(null, playbackOf(&app).player.?.clip);
    try expect(!has(&app.tester, "Pause"));

    // An own one at once, before the server knows.
    try app.hub.receiveMessage(flows.plain, "@alice:matrix.test", try std.fmt.allocPrint(app.hub.arena.allocator(),
        \\{{"msgtype":"m.audio","body":"mine.ogg","url":"{s}"}}
    , .{try app.hub.addMedia(voice)}));
    try app.waitText("mine.ogg");
    try press(&app.tester, "Play");
    try until(&app, .playing);
    app.hub.fault = .{ .match = "/redact/", .status = "500 Internal Server Error", .count = 100 };
    try app.act("mine.ogg", "Delete");
    try app.click("Delete message");
    try expectEqual(null, playbackOf(&app).player.?.clip);
}

test "a thread and the files of a room have the same player" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1240);
    defer app.deinit();
    const ws = &app.state.workspace;
    _ = try sendSound(&app, flows.plain, "tune.ogg", "audio/ogg",
        \\,"m.relates_to":{"rel_type":"m.thread","event_id":"$event0"}
    );
    try app.waitText("1 reply");
    try expect(!has(&app.tester, "Play"));
    try app.click("1 reply");
    try press(&app.tester, "Play");
    try until(&app, .playing);
    try expect(has(&app.tester, "Pause"));
    ws.side_panel_tab = .files;
    try app.waitText("Shared files");
    try expect(has(&app.tester, "Pause"));
    try press(&app.tester, "Pause");
    try until(&app, .paused);
    try press(&app.tester, "Play");
    try until(&app, .playing);
    // Not in the list any more once it is deleted.
    try app.hub.receive(flows.plain, flows.bob, "m.room.redaction", "{\"redacts\":\"$event1\"}");
    try app.waitText("No media or files here yet.");
    try expectEqual(null, playbackOf(&app).player.?.clip);
}

test "the files of a room play its videos" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try startVideo(&app, &fake, 1240);
    defer app.deinit();
    const ws = &app.state.workspace;
    try sendVideo(&app, "film.mp4", "");
    try app.waitText("film.mp4");
    // Beside the conversation, with the same clip in both.
    ws.side_panel_open = true;
    ws.side_panel_tab = .files;
    try app.waitText("Shared media");
    var players: usize = 0;
    for (app.tester.ctx.a11y_items.items) |item| players += @intFromBool(std.mem.eql(u8, item.label, "Play"));
    try expectEqual(2, players);
    try pressNth(&app.tester, "Play", 1);
    try until(&app, .playing);
    try press(&app.tester, "Pause");
    try until(&app, .paused);
}

test "the media panel stays open for the next room, and loads older files on request" {
    var app: App = undefined;
    try app.start(1240);
    defer app.deinit();
    const ws = &app.state.workspace;
    const a = app.hub.arena.allocator();
    try app.hub.receiveMessage(flows.other, flows.bob, "{\"msgtype\":\"m.file\",\"body\":\"elsewhere.pdf\",\"url\":\"mxc://matrix.test/x\"}");
    // One more than a page.
    for (0..51) |i| try app.hub.receiveMessage(flows.plain, flows.bob, try std.fmt.allocPrint(a, "{{\"msgtype\":\"m.file\",\"body\":\"file{d}.pdf\",\"url\":\"mxc://matrix.test/f{d}\"}}", .{ i, i }));
    try app.waitText("file50.pdf");

    try press(&app.tester, "More about this room");
    try press(&app.tester, "Media and files");
    try app.waitText("Load older");
    const list = &ws.media_reader.messages;
    try expectEqual(50, list.items.len);
    try expectEqualStrings("file1.pdf", list.items[0].body);
    // The newest is at the top, so older ones appear where the button was.
    try expect(inPanel(&app, "file50.pdf").?.y < inPanel(&app, "file1.pdf").?.y);
    const before = inPanel(&app, "file1.pdf").?.y;
    app.tester.ctx.focus = nth(&app.tester, "Load older", 0).?;
    app.tester.key(.enter);
    for (0..4000) |_| {
        app.frame();
        if (inPanel(&app, "file0.pdf") != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(51, list.items.len);
    try expectEqual(before, inPanel(&app, "file1.pdf").?.y);
    try app.waitGone("Load older");

    try app.open(flows.other);
    for (0..4000) |_| {
        app.frame();
        if (inPanel(&app, "elsewhere.pdf") != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expect(inPanel(&app, "file50.pdf") == null);
}

fn inPanel(app: *App, text: Text) ?ui.Rect {
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .text and node.rect.x > 1240 - design.space.thread_panel and std.mem.eql(u8, node.content.text.str, text)) return node.rect;
    }
    return null;
}

test "what cannot play here keeps its card" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    for ([_][2]Text{ .{ "phone.aac", "audio/aac" }, .{ "other.m4b", "application/octet-stream" }, .{ "film.ogg", "video/ogg" } }) |file| {
        _ = try sendSound(&app, flows.plain, file[0], file[1], "");
        try app.waitText(file[0]);
        try expect(!has(&app.tester, "Play") and has(&app.tester, "Save as…"));
    }
    try app.open(flows.other);
    for ([_][2]Text{ .{ "phone.m4a", "audio/mp4" }, .{ "mac.m4a", "audio/x-m4a" }, .{ "other.m4a", "application/octet-stream" } }, 1..) |file, count| {
        _ = try sendSound(&app, flows.other, file[0], file[1], "");
        try app.waitText(file[0]);
        var players: usize = 0;
        for (app.tester.ctx.a11y_items.items) |item| players += @intFromBool(std.mem.eql(u8, item.label, "Play"));
        try expectEqual(count, players);
    }
    try app.open(flows.plain);
    // More than a download may have.
    try app.hub.receiveMessage(flows.plain, flows.bob, "{\"msgtype\":\"m.audio\",\"body\":\"long.ogg\",\"url\":\"mxc://matrix.test/long\",\"info\":{\"mimetype\":\"audio/ogg\",\"size\":99000000}}");
    try app.waitText("long.ogg");
    try expect(!has(&app.tester, "Play"));
    _ = try sendSound(&app, flows.plain, "known.flac", "application/octet-stream", "");
    try app.waitText("known.flac");
    try expect(has(&app.tester, "Play"));
}

/// A sound device that takes nothing, and then fails.
const DeadDevice = struct {
    var fails: std.atomic.Value(bool) = .init(false);

    fn step(_: ?*anyopaque, _: *anyopaque, _: ?MediaPlayer.MediaBackend.Wanted) MediaPlayer.MediaBackend.Error!MediaPlayer.MediaBackend.Step {
        return if (fails.load(.acquire)) error.Failed else .idle;
    }
};

test "a sound device that does not open leaves the player in order, and its failure can be tried again" {
    var app: App = undefined;
    var fake: MediaPlayer.Fake = undefined;
    try start(&app, &fake, 1040);
    defer app.deinit();
    const t = &app.tester;
    const player = &playbackOf(&app).player.?;
    var dead = player.backend.vtable.?.*;
    dead.step = DeadDevice.step;
    player.backend.vtable = &dead;
    DeadDevice.fails.store(false, .release);
    _ = try sendSound(&app, flows.plain, "tune.ogg", "audio/ogg", "");
    try app.hub.receiveMessage(flows.plain, flows.bob, "{\"msgtype\":\"m.text\",\"body\":\"below\"}");
    try app.waitText("below");
    const height = t.findText("below").?.y - t.findText("tune.ogg").?.y;
    try press(t, "Play");
    try until(&app, .playing);
    // It opens for seconds, and the controls work.
    for (0..20) |_| try until(&app, .playing);
    try expect(t.hasText("00:00 / 00:10") and has(t, "Pause"));
    try expectEqual(height, t.findText("below").?.y - t.findText("tune.ogg").?.y);
    try press(t, "Pause");
    try until(&app, .paused);
    try press(t, "Play");
    try until(&app, .playing);
    DeadDevice.fails.store(true, .release);
    try until(&app, .failed);
    try expect(t.hasText("Could not play this file.") and has(t, "Try again") and has(t, "Save as…"));
    try expectEqual(height, t.findText("below").?.y - t.findText("tune.ogg").?.y);
    try expectEqual(null, player.next_frame_s);

    DeadDevice.fails.store(false, .release);
    try press(t, "Try again");
    try until(&app, .playing);
    try expect(!t.hasText("Could not play this file."));
}

const Stage = struct {
    playback: *Playback,
    worker: *Inbox.Worker,
    width: f32 = 420,
    message: Inbox.Message = .{
        .sender = flows.bob,
        .body = "tune.ogg",
        .time = "",
        .event_id = "$a",
        .media = .{ .msgtype = .audio, .body = "tune.ogg", .source = .{ .plain = matrix.MxcUri.parse("mxc://test/a") catch unreachable } },
    },

    fn view(self: *Stage, c: *ui.Context) void {
        self.playback.begin(c, io, self.worker);
        const root = ui.div(c).column().w(self.width);
        defer root.end();
        if (self.playback.canPlay(self.message)) _ = self.playback.view(c, design.presets[0], self.message);
        ui.text(c, "below", .{});
    }

    fn uiView(self: *Stage) ui.View {
        var v: ui.View = .init(self, view);
        v.after_frame = struct {
            fn call(p: *anyopaque, c: *ui.Context) void {
                const stage: *Stage = @ptrCast(@alignCast(p));
                stage.playback.afterFrame(c);
            }
        }.call;
        return v;
    }
};

test "a player keeps its height in every state and holds all of it" {
    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    var playback: Playback = .{};
    defer playback.deinit();
    var stage: Stage = .{ .playback = &playback, .worker = &worker };
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, stage.uiView(), .{ .width = 900, .height = 400 });
    defer t.deinit();
    const player = &playback.player.?;
    // The font of the system, and others, as each computer has its own.
    const family = "player-metrics";
    defer ui.unregisterFontFamilies(family);
    for ([_]?ui.test_font.Options{
        null,
        .{ .advance = 350, .ascent = 700, .descent = 150 },
        .{ .advance = 550, .ascent = 950, .descent = 250 },
        .{ .advance = 800, .ascent = 1200, .descent = 500 },
    }, 0..) |metrics, font| for (0..23) |step| {
        if (step == 0) if (metrics) |options| {
            var made = options;
            made.ranges = &.{ .{ 0x20, 0x7e }, .{ 0xb7, 0xb7 }, .{ 0x2026, 0x2026 } };
            const bytes = try ui.test_font.build(std.testing.allocator, made);
            defer std.testing.allocator.free(bytes);
            ui.unregisterFontFamilies(family);
            try ui.registerFontFace(std.testing.allocator, .{ .family = family, .bytes = bytes, .weight = .{ 1, 1000 } });
            t.theme.font = family;
            stage.message.waveform = @splat(255);
        };
        const width: f32 = @floatFromInt(240 + 10 * step);
        stage.width = width;
        player.stop();
        t.ctx.changed = true;
        t.settle(0.2);
        const idle = t.findText("below").?.y;
        for (std.enums.values(MediaPlayer.State)) |state| {
            player.stop();
            if (state != .idle) {
                player.request(std.hash.Wyhash.hash(0, "$a"));
                if (state != .loading) player.waiting = false;
                player.shared_status = .{ .phase = switch (state) {
                    .unsupported => .unsupported,
                    .failed => .failed,
                    else => .open,
                }, .info = .{ .has_audio = true, .duration_ms = 3_599_000 }, .seek_serial = player.want.seek_serial };
                player.status = player.shared_status;
                player.playing = state == .playing;
                player.started = state != .ready;
                player.ended = state == .ended;
            }
            t.ctx.changed = true;
            t.settle(0.2);
            try expectEqual(idle, t.findText("below").?.y);
            var bottom: f32 = 0;
            for (t.ctx.nodes.items[2..]) |node| {
                if (node.content == .text and std.mem.eql(u8, node.content.text.str, "below")) continue;
                // An icon ends the last line where the player can only save.
                if (node.content == .text or node.content == .image) bottom = @max(bottom, node.rect.y + node.rect.h);
                // The boxes too, but for the two around the player. Edges are rounded to half a point.
                if (node.rect.y + node.rect.h > idle or node.rect.x + node.rect.w > width + 0.5) {
                    std.debug.print("font {d}, {d} wide, {t}: {any} sticks out\n", .{ font, width, state, node.rect });
                    return error.WrongSize;
                }
            }
            if (bottom > idle or bottom < idle - 48) {
                std.debug.print("font {d}, {d} wide, {t}: ends at {d} of {d}\n", .{ font, width, state, bottom, idle });
                return error.WrongHeight;
            }
        }
    };
}

test "a video keeps its height in every state and width, whatever its sender claims" {
    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    var playback: Playback = .{};
    defer playback.deinit();
    var stage: Stage = .{ .playback = &playback, .worker = &worker };
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, stage.uiView(), .{ .width = 900, .height = 900 });
    defer t.deinit();
    const player = &playback.player.?;
    for ([_][2]?u64{ .{ 1920, 1080 }, .{ 1080, 1920 }, .{ null, null }, .{ 1, 1 << 40 } }) |claimed| for ([_]f32{ 240, 320, 420, 800 }) |width| {
        stage.width = width;
        stage.message.media = .{ .msgtype = .video, .body = "film.mp4", .source = .{ .plain = try .parse("mxc://test/a") }, .info = .{ .mimetype = "video/mp4", .w = claimed[0], .h = claimed[1] } };
        player.stop();
        t.ctx.changed = true;
        t.settle(0.2);
        const idle = t.findText("below").?.y;
        for (std.enums.values(MediaPlayer.State)) |state| {
            player.stop();
            if (state != .idle) {
                player.request(std.hash.Wyhash.hash(0, "$a"));
                if (state != .loading) player.waiting = false;
                player.shared_status = .{ .phase = switch (state) {
                    .unsupported => .unsupported,
                    .failed => .failed,
                    else => .open,
                }, .info = .{ .has_audio = true, .has_video = true, .duration_ms = 3_599_000 }, .seek_serial = player.want.seek_serial };
                player.status = player.shared_status;
                player.playing = state == .playing;
                player.started = state != .ready;
                player.ended = state == .ended;
            }
            t.ctx.changed = true;
            t.settle(0.2);
            errdefer std.debug.print("{any}, {d} wide, {t}\n", .{ claimed, width, state });
            try expectEqual(idle, t.findText("below").?.y);
            for (t.ctx.nodes.items[2..]) |node| {
                if (node.content == .text and std.mem.eql(u8, node.content.text.str, "below")) continue;
                if (node.rect.y + node.rect.h > idle or node.rect.x + node.rect.w > width + 0.5) {
                    std.debug.print("{any} sticks out of {d}\n", .{ node.rect, idle });
                    return error.WrongSize;
                }
            }
        }
    };
}

test "a clip stays with its message while that is sent and edited, but not with another file" {
    var worker: Inbox.Worker = .{};
    defer worker.deinit(io);
    var playback: Playback = .{};
    defer playback.deinit();
    var fake: MediaPlayer.Fake = .{ .info = .{ .has_audio = true, .duration_ms = 1000 } };
    var stage: Stage = .{ .playback = &playback, .worker = &worker };
    var m = &stage.message;
    m.event_id = null;
    m.transaction_id = "txn";
    m.delivery = .pending;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, stage.uiView(), .{ .width = 500, .height = 300 });
    defer t.deinit();
    const player = &playback.player.?;
    player.backend = fake.backend();
    t.ctx.changed = true;
    t.settle(0.1);
    try press(&t, "Play");
    playback.fetching = null;
    const clip = player.clip.?;
    // The player wipes it.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const bytes = try arena.allocator().dupe(u8, "clip");
    player.load(clip, arena, bytes);
    m.event_id = "$sent";
    m.delivery = .synced;
    playback.check(&.{m.*}, &.{}, false);
    m.edited = true;
    m.media.?.body = "A caption";
    m.media.?.filename = "tune.ogg";
    playback.check(&.{m.*}, &.{}, false);
    // Not loaded any more.
    playback.check(&.{}, &.{}, false);
    try expectEqual(clip, player.clip);
    t.ctx.changed = true;
    t.settle(0.1);
    try expect(has(&t, "Stop loading") or has(&t, "Pause"));
    m.media.?.source = .{ .plain = try .parse("mxc://test/b") };
    playback.check(&.{m.*}, &.{}, false);
    try expectEqual(null, player.clip);

    // One that only the list of files has goes on when newer files push it out of the list, and stops
    // when it is gone although the list goes back further, or to the start of the room.
    const newer: Inbox.Message = .{ .sender = flows.bob, .body = "", .time = "", .event_id = "$new", .position = 9 };
    const older: Inbox.Message = .{ .sender = flows.bob, .body = "", .time = "", .event_id = "$old", .position = 2 };
    m.position = 5;
    for ([_]bool{ false, true }) |to_the_start| {
        player.request(clip);
        playback.source = std.hash.Wyhash.hash(0, "mxc://test/b");
        playback.check(&.{}, &.{ m.*, newer }, true);
        playback.check(&.{}, &.{newer}, true);
        try expectEqual(clip, player.clip);
        if (to_the_start) playback.check(&.{}, &.{newer}, false) else playback.check(&.{}, &.{ older, newer }, true);
        try expectEqual(null, player.clip);
    }
    // The conversation is read apart, and can still have what the files no longer do.
    player.request(clip);
    playback.source = std.hash.Wyhash.hash(0, "mxc://test/b");
    playback.check(&.{m.*}, &.{ m.*, newer }, false);
    try expectEqual(clip, player.clip);
    playback.check(&.{m.*}, &.{newer}, false);
    try expectEqual(null, player.clip);
    // Nor does a list that was never read say anything.
    player.request(clip);
    playback.check(&.{}, &.{}, false);
    try expectEqual(clip, player.clip);
}

test "a voice message plays through the real helper, with its waveform" {
    _ = try Sound.testSound();
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    _ = try sendSound(&app, flows.plain, "voice.ogg", "audio/ogg",
        \\,"org.matrix.msc3245.voice":{},"org.matrix.msc1767.audio":{"duration":1000,"waveform":[0,512,1024]}
    );
    try app.waitText("voice.ogg");
    const messages = app.state.workspace.reader.messages.items;
    const bars = messages[messages.len - 1].waveform orelse return error.NoWaveform;
    try expect(bars[0] == 0 and bars[24] == 127 and bars[47] == 255);
    try expectEqual(.silent, playbackOf(&app).sound.?.output);
    try press(&app.tester, "Play");
    try until(&app, .playing);
    // Of the clip itself, not what the sender claims.
    try app.waitText("00:00 / 00:01");
    try until(&app, .ended);
}

const m4a = @embedFile("testdata/tone.m4a");

test "an M4A file plays, seeks and ends through the real helper, or can be saved" {
    _ = try Sound.testSound();
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    _ = try sendFile(&app, flows.plain, m4a, "tune.m4a", "audio/mp4", "");
    try app.waitText("tune.m4a");
    try press(&app.tester, "Play");
    const player = &playbackOf(&app).player.?;
    if (!try canDecode(&app.tester, player)) {
        app.frame();
        try expect(!has(&app.tester, "Play") and has(&app.tester, "Save as…"));
        return error.SkipZigTest;
    }
    try until(&app, .playing);
    try app.waitText("00:00 / 00:01");
    // A click in the middle.
    try press(&app.tester, "Position");
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (player.snapshot(player.clip.?).position_ms >= 480) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try until(&app, .ended);
    try expect(has(&app.tester, "Play again"));
}

/// Waits until the clip is open. False without a decoder, which only CI promises.
fn canDecode(t: *ui.Tester, player: *MediaPlayer) !bool {
    for (0..4000) |_| {
        t.settle(0.05);
        switch (player.snapshot(player.clip.?).state) {
            .idle, .loading => try std.Io.sleep(io, .fromMilliseconds(5), .awake),
            .unsupported => return if (@import("build_options").require_decoders) error.NoDecoder else false,
            .failed => return error.Failed,
            else => return true,
        }
    }
    return error.Timeout;
}

test "a video plays through the real helpers, jumps and ends, or can be saved" {
    _ = try Sound.testSound();
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    try sendVideo(&app, "film.mp4", ",\"duration\":3000");
    try app.waitText("film.mp4");
    try press(&app.tester, "Play");
    const player = &playbackOf(&app).player.?;
    if (!try canDecode(&app.tester, player)) return error.SkipZigTest;
    try until(&app, .playing);
    try press(&app.tester, "Expand video");
    // A click in the middle.
    try press(&app.tester, "Position");
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const now = player.snapshot(player.clip.?);
        if (now.position_ms >= 1300 and now.frame != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(1, app.tester.ctx.textures.items.len);
    try expect(app.tester.shortcut(.{ .key = ui.Shortcut.escape }));
    try until(&app, .ended);
    try expect(has(&app.tester, "Play again"));
}

test "a video of an encrypted room plays, and only its ciphertext leaves memory" {
    try playEncrypted(count_mp4, "film.mp4", "video/mp4");
}

test "a voice message of an encrypted room plays, and only its ciphertext leaves memory" {
    try playEncrypted(voice, "voice.ogg", "audio/ogg");
}

test "an M4A file of an encrypted room plays, and only its ciphertext leaves memory" {
    try playEncrypted(m4a, "tune.m4a", "audio/mp4");
}

fn playEncrypted(bytes: Text, name: Text, mime: Text) !void {
    _ = try Sound.testSound();
    if (!Inbox.Crypto.enabled) return error.SkipZigTest;
    var hub: TestHomeserver = undefined;
    try encryption.startHub(&hub);
    defer hub.deinit();
    var a: encryption.Device = undefined;
    try a.start(&hub, 0);
    defer a.deinit();
    const ws = &a.state.workspace;
    try a.waitText(encryption.room);
    for (0..4000) |_| {
        a.frame();
        if (ws.worker.crypto.getStatus() == .ready) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    _ = ws.worker.submit(.{ .send_media = .{ .room_id = encryption.room, .path = name, .bytes = bytes, .msgtype = if (std.mem.startsWith(u8, mime, "video/")) .video else .audio, .content_type = mime } }).?;
    try a.waitText(name);
    try press(&a.tester, "Play");
    const player = &ws.playback.player.?;
    if (!try canDecode(&a.tester, player)) return error.SkipZigTest;
    for (0..4000) |_| {
        a.tester.settle(0.05);
        const state = player.snapshot(player.clip orelse return error.Stopped).state;
        if (state == .ended) break;
        try expect(state != .failed and state != .unsupported);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(1, hub.count("/media/download/"));
    const part = bytes[bytes.len / 2 ..][0..64];
    try hub.expectNeverReceived(part);
    try expect(!try @import("client/tests.zig").dirContains(a.tmp.dir, part));
}
