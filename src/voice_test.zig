//! Voice messages from the click on the microphone to the event that others get.
const std = @import("std");
const ui = @import("nanoui").ui;
const matrix = @import("matrix");
const Inbox = @import("Inbox.zig");
const Recorder = @import("Recorder.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const Workspace = @import("Workspace.zig");
const flows = @import("relations_test.zig");
const encryption = @import("encryption_test.zig");
const playback = @import("playback_test.zig");
const App = flows.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const has = playback.has;
const press = playback.press;

/// Draws frames until the recording has some sound.
fn waitSound(t: *ui.Tester, ws: *Workspace) !void {
    for (0..4000) |_| {
        t.settle(0.05);
        if ((ws.voices.recorder orelse return error.Stopped).elapsedMs() >= 1000) return;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    return error.Timeout;
}

/// The same until there is no recorder any more.
fn waitEnd(t: *ui.Tester, ws: *Workspace) !void {
    for (0..4000) |_| {
        t.settle(0.05);
        if (ws.voices.recorder == null) return t.settle(0.05);
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    return error.Timeout;
}

fn wasReceived(hub: *TestHomeserver, part: []const u8) bool {
    return if (hub.expectNeverReceived(part)) false else |_| true;
}

fn record(t: *ui.Tester, ws: *Workspace) !void {
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    try press(t, "Finish recording");
    try waitEnd(t, ws);
}

test "one click records, the next one finishes, and the message has its sound, length and waveform" {
    _ = try @import("Sound.zig").testSound();
    for ([_]f32{ 1040, 420 }) |width| {
        errdefer std.debug.print("at {d}\n", .{width});
        var app: App = undefined;
        try app.start(width);
        defer app.deinit();
        const ws = &app.state.workspace;
        const t = &app.tester;
        const draft = ws.draftFor(flows.plain).?;
        draft.set("written before");
        try press(t, "Record a voice message");
        try waitSound(t, ws);
        try expect(t.hasText("Recording") and t.hasText("Cancel recording"));
        // Nothing is sent before the user says so.
        try press(t, "Finish recording");
        try waitEnd(t, ws);
        try expect(ws.staged_attachment.?.voice != null and has(t, "Record a voice message"));

        // To hear it needs no server.
        try press(t, "Play");
        try playback.until(&app, .playing);
        try expectEqual(0, app.hub.count("/media/v3/upload"));
        const bytes = try std.testing.allocator.dupe(u8, ws.staged_attachment.?.bytes.?);
        defer std.testing.allocator.free(bytes);
        const voice = ws.staged_attachment.?.voice.?;
        try t.clickText("Send");
        t.settle(0.05);
        try expect(ws.staged_attachment == null and ws.playback.player.?.clip == null);
        // Others would not see a text with it.
        try std.testing.expectEqualStrings("written before", draft.text());

        for (0..4000) |_| {
            t.settle(0.05);
            const messages = ws.reader.messages.items;
            if (messages.len > 0) if (messages[messages.len - 1].media) |media| {
                try expectEqual(.audio, media.msgtype);
                try std.testing.expectEqualStrings("Voice message.ogg", media.body);
                try std.testing.expectEqualStrings("audio/ogg", media.info.?.mimetype.?);
                try expectEqual(voice.duration_ms, media.info.?.duration.?);
                try expectEqual(bytes.len, media.info.?.size.?);
                // What came back is what was measured.
                try expectEqual(@import("ui/MediaPlayer.zig").barsOf(&voice.waveform), messages[messages.len - 1].waveform.?);
                break;
            };
            try io.sleep(.fromMilliseconds(2), .awake);
        } else return error.Timeout;
        try expectEqual(1, app.hub.count("/media/v3/upload"));
        try expect(wasReceived(&app.hub, bytes[bytes.len / 2 ..][0..64]));
        try expect(wasReceived(&app.hub, "\"org.matrix.msc3245.voice\":{}"));
    }
}

fn waitUpload(app: *App, count: usize) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.hub.count("/send/m.room.message/") == count) return;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    return error.Timeout;
}

test "Send sends a recording that still runs, in one step" {
    const Way = enum { button, enter, leave };
    for ([_]f32{ 1040, 420 }) |width| {
        var app: App = undefined;
        try app.start(width);
        defer app.deinit();
        const ws = &app.state.workspace;
        const t = &app.tester;
        for (std.enums.values(Way), 1..) |way, count| {
            errdefer std.debug.print("{t} at {d}\n", .{ way, width });
            const draft = ws.draftFor(flows.plain).?;
            // Others would not see a text with it. Enter sends what was written, if there is any.
            draft.set(if (way == .button) "written before" else "");
            try press(t, "Record a voice message");
            try waitSound(t, ws);
            if (way == .enter) t.key(.enter) else try t.clickText("Send");
            // Also if the user goes on at once.
            if (way == .leave) try app.open(flows.other);
            for (0..4000) |_| {
                t.settle(0.05);
                try expect(ws.staged_attachment == null);
                if (ws.voices.recorder == null) break;
                try io.sleep(.fromMilliseconds(2), .awake);
            } else return error.Timeout;
            try expect(ws.staged_attachment == null and ws.voices.kept.items.len == 0);
            if (way == .leave) try app.open(flows.plain);
            try std.testing.expectEqualStrings(if (way == .button) "written before" else "", ws.draftFor(flows.plain).?.text());
            try waitUpload(&app, count);
            try expectEqual(count, app.hub.count("/media/v3/upload"));
            try expect(wasReceived(&app.hub, "\"org.matrix.msc3245.voice\":{}"));
        }
        // All in the room they were made for.
        const messages = &ws.reader.messages;
        for (0..4000) |_| {
            t.settle(0.05);
            var voices: usize = 0;
            for (messages.items) |message| voices += @intFromBool(message.waveform != null);
            if (voices == 3) break;
            try io.sleep(.fromMilliseconds(2), .awake);
        } else return error.Timeout;
    }
}

test "a recording that could not be sent is kept to try again" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    try t.clickText("Send");
    for (0..4000) |_| {
        ws.worker.storage_failed = true;
        t.settle(0.05);
        if (ws.voices.recorder == null) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    } else return error.Timeout;
    ws.worker.storage_failed = false;
    t.settle(0.05);
    try expect(t.hasText("Could not start the upload."));
    try expect(ws.staged_attachment.?.voice != null);
    try expectEqual(0, app.hub.count("/media/v3/upload"));
    try t.clickText("Send");
    try waitUpload(&app, 1);
}

test "a text is written and sent while it records" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    t.typeText("one moment");
    t.key(.enter);
    try app.waitText("one moment");
    try expect(ws.voices.recorder != null and !ws.voices.finishing);
    try expectEqual(0, app.hub.count("/media/v3/upload"));
}

test "Send with nothing recorded says so and sends nothing" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.voices.input = .silent;
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    try t.clickText("Send");
    try waitEnd(t, ws);
    try expect(t.hasText("The microphone gave only silence. Check that it is not muted and that Zatrix may use it."));
    // Before the microphone is even open.
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    ws.voices.recorder.?.state.store(.opening, .release);
    try t.clickText("Send");
    try waitEnd(t, ws);
    try expect(t.hasText("The recording was too short."));
    try expect(ws.staged_attachment == null and ws.voices.kept.items.len == 0);
    try expectEqual(0, app.hub.count("/media/v3/upload"));
}

test "a recording stays with its room, and Cancel or signing out drops it" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    // While it still records, and once it is there.
    for ([_]bool{ true, false }) |is_recording| {
        try press(t, "Record a voice message");
        try waitSound(t, ws);
        if (!is_recording) {
            try press(t, "Finish recording");
            try waitEnd(t, ws);
        }
        try app.open(flows.other);
        try waitEnd(t, ws);
        try expect(ws.staged_attachment == null and ws.voices.kept.items.len == 1);
        try app.open(flows.plain);
        t.settle(0.05);
        t.settle(0.05);
        try expect(ws.staged_attachment.?.voice != null and ws.voices.kept.items.len == 0);
        try t.clickText("Remove");
        t.settle(0.05);
        try expect(ws.staged_attachment == null);
    }
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    try t.clickText("Cancel recording");
    t.settle(0.05);
    try expect(ws.voices.recorder == null and ws.staged_attachment == null);
    // Both of what can be there.
    try record(t, ws);
    try app.open(flows.other);
    try press(t, "Record a voice message");
    ws.resetSession(io, &t.ctx);
    try expect(ws.voices.recorder == null and ws.voices.kept.items.len == 0);
}

test "what the microphone does not give is told" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    ws.voices.input = .silent;
    try record(t, ws);
    try expect(t.hasText("The microphone gave only silence. Check that it is not muted and that Zatrix may use it."));
    try expect(ws.staged_attachment == null);
}

test "a voice message of an encrypted room leaves only as ciphertext" {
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
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try record(&a.tester, ws);
    const bytes = try std.testing.allocator.dupe(u8, ws.staged_attachment.?.bytes.?);
    defer std.testing.allocator.free(bytes);
    try a.tester.clickText("Send");
    try a.waitText("Voice message.ogg");
    const messages = ws.reader.messages.items;
    const sent = messages[messages.len - 1];
    try expect(sent.media.?.source == .encrypted and sent.waveform != null);
    const part = bytes[bytes.len / 2 ..][0..64];
    try hub.expectNeverReceived(part);
    for ([_][]const u8{ "msc3245", "msc1767", "Voice message" }) |secret| try hub.expectNeverReceived(secret);
    try hub.expectNeverReceived("waveform");
    try expect(!try @import("client/tests.zig").dirContains(a.tmp.dir, part));
}

test "the microphone is off as soon as nothing shows that it is on" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    ws.settings.is_open = true;
    t.ctx.changed = true;
    try waitEnd(t, ws);
    ws.settings.is_open = false;
    app.frame();
    // What was said is still there.
    try expect(ws.staged_attachment.?.voice != null);
    try t.clickText("Remove");
    t.settle(0.05);

    // A picture over the window hides the composer, which is still drawn.
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    ws.picture_viewer.shown = .{ .key = "none", .preview_key = "none", .info = .{}, .label = "", .source = undefined, .room = 0 };
    t.ctx.changed = true;
    t.settle(0.05);
    ws.picture_viewer.shown = null;
    try waitEnd(t, ws);
    try expect(ws.staged_attachment.?.voice != null);
    try t.clickText("Remove");
    t.settle(0.05);

    // Without any room left.
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    // No sync may bring them back.
    app.hub.fault = .{ .match = "/sync", .status = "503 Service Unavailable", .count = 100_000 };
    for (0..4000) |_| {
        ws.worker.rooms.items = &.{};
        t.ctx.changed = true;
        t.settle(0.05);
        if (ws.voices.recorder == null) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    } else return error.Timeout;
}

test "Cancel recording stays in place and in the window, however loud it is" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    for ([_]f32{ 1040, 320 }) |width| {
        t.size.w = width;
        // A narrow window shows the list of rooms first.
        ws.show_room = true;
        var first: ?ui.Rect = null;
        for (0..12) |i| {
            ws.voices.recorder.?.level.store(if (i % 2 == 0) 1 else 0, .release);
            app.frame();
            if (i < 4) continue;
            const id = for (t.ctx.a11y_items.items) |item| {
                if (std.mem.eql(u8, item.label, "Cancel recording")) break item.id;
            } else return error.MissingControl;
            const rect = t.ctx.rects.get(id).?;
            try expect(rect.x + rect.w <= width - 12);
            if (width > 500) try expect(rect.x + rect.w > width - 40);
            try expectEqual(rect, first orelse rect);
            first = rect;
        }
    }
}

test "a reply and a voice message do not get into each other's way" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try app.act("from bob", "Reply");
    try press(t, "Record a voice message");
    try expect(ws.voices.recorder == null and t.hasText("Send or cancel the reply or edit first."));
    ws.message_actions.cancel();
    app.frame();
    try record(t, ws);
    try app.act("from bob", "Reply");
    try t.clickText("Send");
    t.settle(0.05);
    try expect(t.hasText("Cancel the reply or edit to send the voice message."));
    try expect(ws.staged_attachment.?.voice != null);
}

test "a voice message whose event fails is sent once by Retry" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    try record(&app.tester, ws);
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "503 Service Unavailable", .after = true };
    try app.tester.clickText("Send");
    try app.waitText("Retry");
    try app.click("Retry");
    // The server got it twice, and knows it by its transaction.
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (ws.reader.messages.items.len == 2 and app.hub.count("/send/m.room.message/") == 2) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    } else return error.Timeout;
    app.frame();
    try expect(ws.reader.messages.items.len == 2 and ws.reader.messages.items[1].waveform != null);
    try expectEqual(1, app.hub.count("/media/v3/upload"));
}

test "neither a file nor another recording replaces a voice message" {
    var app: App = undefined;
    try app.start(1040);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try app.tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "text" });
    const path = try app.tmp.dir.realPathFileAlloc(io, "file.txt", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try press(t, "Record a voice message");
    try waitSound(t, ws);
    try expect(!ws.stageAttachment(io, path));
    try press(t, "Finish recording");
    try waitEnd(t, ws);
    try expect(!ws.stageAttachment(io, path));
    try press(t, "Record a voice message");
    try expect(ws.voices.recorder == null and ws.staged_attachment.?.voice != null);
    try expect(t.hasText("Send or remove the voice message first."));
    // Nor does a recording replace a file.
    try t.clickText("Remove");
    t.settle(0.05);
    try expect(ws.stageAttachment(io, path));
    app.frame();
    try press(t, "Record a voice message");
    try expect(ws.voices.recorder == null and t.hasText("Send or remove the attachment first."));
}
