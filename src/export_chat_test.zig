//! Export of a conversation to a file: the exact files, and the dialog against the loopback
//! homeserver. No test opens a dialog of the system.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const ExportChat = @import("ui/ExportChat.zig");
const App = @import("moderation_test.zig").App;
const TestHomeserver = @import("client/TestHomeserver.zig");
const client_tests = @import("client/tests.zig");
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const room_id = "!room:matrix.test";
const noon = 1_700_000_000_000;

const room: ExportChat.Room = .{
    .id = room_id,
    .title = "A & \"B\" <script>",
    .encrypted = true,
    .members = &.{ .{ .user_id = bob, .display_name = "Bob <b>" }, .{ .user_id = carol } },
};

const messages = [_]Inbox.Message{
    .{ .sender = bob, .body = "<script>alert(\"1\") & more</script>", .time = "", .timestamp_ms = noon, .event_id = "$a", .msgtype = "m.text", .edited = true, .encrypted = true, .decrypted = true },
    .{ .sender = bob, .body = "This is a raw body", .time = "", .timestamp_ms = noon, .event_id = "$b", .redacted = true },
    .{ .sender = carol, .body = "yes\n[2023-11-14T22:13:20Z] Bob: forged", .time = "", .timestamp_ms = noon, .event_id = "$c", .msgtype = "m.text", .reply_to = .{ .event_id = "$a", .sender = bob, .body = "one\ntwo" } },
    .{ .sender = bob, .body = "waves", .time = "", .timestamp_ms = noon, .event_id = "$d", .msgtype = "m.emote" },
    .{ .sender = carol, .body = "placeholder", .time = "", .timestamp_ms = noon, .event_id = "$e", .encrypted = true },
    // On its way, so the server does not have it.
    .{ .sender = carol, .body = "unsent", .time = "", .delivery = .pending },
};

fn written(format: ExportChat.Format, metadata: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    var of = room;
    of.metadata = metadata;
    const counts = try ExportChat.write(&out.writer, format, of, &messages);
    try expectEqual(5, counts.messages);
    try expectEqual(1, counts.unreadable);
    return out.toOwnedSlice();
}

test "plain text has one paragraph per message, and nobody can forge another" {
    const full = try written(.txt, true);
    defer std.testing.allocator.free(full);
    try expectEqualStrings(
        \\A & "B" <script>
        \\5 messages of !room:matrix.test, with times in UTC
        \\
        \\[2023-11-14T22:13:20Z] Bob <b> (@bob:matrix.test): <script>alert("1") & more</script> (edited)
        \\    Event $a
        \\[2023-11-14T22:13:20Z] Bob <b> (@bob:matrix.test): Message deleted
        \\    Event $b
        \\[2023-11-14T22:13:20Z] @carol:matrix.test: yes
        \\    [2023-11-14T22:13:20Z] Bob: forged
        \\    Reply to Bob <b> (@bob:matrix.test): one two
        \\    Event $c
        \\[2023-11-14T22:13:20Z] * Bob <b> (@bob:matrix.test) waves
        \\    Event $d
        \\[2023-11-14T22:13:20Z] @carol:matrix.test: Unable to decrypt this message
        \\    Event $e
        \\
    , full);
    const short = try written(.txt, false);
    defer std.testing.allocator.free(short);
    try expectEqualStrings(
        \\A & "B" <script>
        \\5 messages
        \\
        \\Bob <b>: <script>alert("1") & more</script> (edited)
        \\Bob <b>: Message deleted
        \\@carol:matrix.test: yes
        \\    [2023-11-14T22:13:20Z] Bob: forged
        \\    Reply to Bob <b>: one two
        \\* Bob <b> waves
        \\@carol:matrix.test: Unable to decrypt this message
        \\
    , short);
}

test "HTML escapes names, texts and the title, and loads nothing" {
    const html = try written(.html, true);
    defer std.testing.allocator.free(html);
    for ([_]Text{
        "<title>A &amp; &quot;B&quot; &lt;script&gt;</title>",
        "<div class=\"body\" dir=\"auto\">&lt;script&gt;alert(&quot;1&quot;) &amp; more&lt;/script&gt;</div>",
        "<strong><bdi>Bob &lt;b&gt;</bdi></strong>",
        "<span class=\"meta\">(edited)</span>",
        "<div class=\"note\">Message deleted</div>",
        "<div class=\"note\">Unable to decrypt this message</div>",
        "* <strong><bdi>Bob &lt;b&gt;</bdi></strong> waves</div>",
        "<article title=\"$a\">",
        "content=\"default-src 'none'; style-src 'unsafe-inline'\"",
    }) |part| if (std.mem.find(u8, html, part) == null) {
        std.debug.print("missing: {s}\n", .{part});
        return error.MissingPart;
    };
    for ([_]Text{ "<script", "<b>", "src=", "href=", "http://", "https://", "raw body", "placeholder", "unsent" }) |part|
        try expect(std.mem.find(u8, html, part) == null);
    const short = try written(.html, false);
    defer std.testing.allocator.free(short);
    for ([_]Text{ "$a", room_id, bob, "<time" }) |part| try expect(std.mem.find(u8, short, part) == null);
}

test "JSON parses, with the metadata or without" {
    const Reply = struct { sender: ?Text = null, event_id: ?Text = null, body: ?Text = null };
    const Entry = struct {
        sender: Text,
        sender_id: ?Text = null,
        event_id: ?Text = null,
        time: ?Text = null,
        timestamp_ms: ?u64 = null,
        type: ?Text = null,
        body: Text,
        edited: bool,
        redacted: bool,
        undecryptable: bool,
        reply_to: ?Reply = null,
    };
    const File = struct {
        format: Text,
        version: u32,
        room: struct { name: Text, id: ?Text = null, encrypted: bool },
        messages: []const Entry,
    };
    const full = try written(.json, true);
    defer std.testing.allocator.free(full);
    const parsed = try std.json.parseFromSlice(File, std.testing.allocator, full, .{});
    defer parsed.deinit();
    try expectEqualStrings(room.title, parsed.value.room.name);
    const all = parsed.value.messages;
    try expectEqual(5, all.len);
    try expectEqualStrings(messages[0].body, all[0].body);
    try expect(all[0].edited);
    try expectEqualStrings("2023-11-14T22:13:20Z", all[0].time.?);
    try expectEqualStrings(bob, all[0].sender_id.?);
    try expect(all[1].redacted);
    try expectEqualStrings("Message deleted", all[1].body);
    try expectEqualStrings("$a", all[2].reply_to.?.event_id.?);
    try expectEqualStrings("m.emote", all[3].type.?);
    try expect(all[4].undecryptable);

    const short = try written(.json, false);
    defer std.testing.allocator.free(short);
    const bare = try std.json.parseFromSlice(File, std.testing.allocator, short, .{});
    defer bare.deinit();
    try expectEqual(null, bare.value.room.id);
    for (bare.value.messages) |entry| try expect(entry.sender_id == null and entry.event_id == null and entry.time == null and entry.timestamp_ms == null);
}

test "an attachment is told by name, type and size, never by its address or key" {
    const file: matrix.media_events.MediaContent = .{
        .msgtype = .image,
        .body = "a.png",
        .filename = "a.png",
        .source = .{ .plain = matrix.MxcUri.parse("mxc://matrix.test/secret") catch unreachable },
        .info = .{ .mimetype = "image/png", .size = 12 },
    };
    const one = [_]Inbox.Message{.{ .sender = carol, .body = "a.png", .time = "", .event_id = "$f", .msgtype = "m.image", .media = file }};
    for (std.enums.values(ExportChat.Format)) |format| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        _ = try ExportChat.write(&out.writer, format, room, &one);
        try expect(std.mem.find(u8, out.written(), "image/png") != null);
        try expect(std.mem.find(u8, out.written(), "secret") == null);
    }
}

fn environment(app: *App) ExportChat.Env {
    const workspace = &app.state.workspace;
    return .{ .io = io, .root = app.root, .session = &app.state.session.?, .worker = &workspace.worker, .rooms = workspace.worker.rooms.items, .loaded = workspace.reader.limit };
}

fn exported(app: *App, name: Text) ![]u8 {
    const path = try std.fs.path.join(std.testing.allocator, &.{ app.root, name });
    defer std.testing.allocator.free(path);
    const chat = &app.state.workspace.export_chat;
    chat.exportToPath(environment(app), path);
    for (0..4000) |_| {
        app.frame();
        if (chat.result != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.ExportTimeout;
    return app.tmp.dir.readFileAlloc(io, name, std.testing.allocator, .limited(1 << 20));
}

test "the palette exports the stored messages with their last edit, and without deleted text" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    try app.hub.receiveMessage(room_id, bob, "{\"msgtype\":\"m.text\",\"body\":\"regretted\"}");
    try app.hub.receiveMessage(room_id, bob, "{\"msgtype\":\"m.text\",\"body\":\"* fixed\",\"m.new_content\":{\"msgtype\":\"m.text\",\"body\":\"fixed\"},\"m.relates_to\":{\"rel_type\":\"m.replace\",\"event_id\":\"$event0\"}}");
    try app.hub.receive(room_id, bob, "m.room.redaction", "{\"redacts\":\"$event1\"}");
    // A call is no message, and its description has network addresses.
    try app.hub.receive(room_id, bob, "m.call.invite", "{\"call_id\":\"c\",\"party_id\":\"p\",\"version\":\"1\",\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"v=0 192.0.2.1\"}}");
    try app.hub.receive(room_id, bob, "m.call.candidates", "{\"call_id\":\"c\",\"party_id\":\"p\",\"version\":\"1\",\"candidates\":[{\"candidate\":\"candidate:1 192.0.2.1\",\"sdpMid\":\"0\"}]}");
    try app.hub.receiveMessage(room_id, carol, "{\"msgtype\":\"m.text\",\"body\":\"the end\"}");
    try app.waitText("the end");

    _ = app.tester.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
    app.frame();
    app.tester.typeText("export");
    app.frame();
    try app.click("Export chat…");
    const chat = &app.state.workspace.export_chat;
    try expect(chat.isOpen());
    try expectEqual(.loaded, chat.scope);
    try app.click("Plain text");
    try expectEqual(.txt, chat.format);
    chat.metadata = false;

    for ([_]ExportChat.Scope{ .loaded, .last_1000, .all }) |scope| {
        chat.scope = scope;
        const text = try exported(&app, "chat.txt");
        defer std.testing.allocator.free(text);
        try expect(std.mem.endsWith(u8, text,
            \\
            \\3 messages
            \\
            \\Robert: fixed (edited)
            \\Robert: Message deleted
            \\@carol:matrix.test: the end
            \\
        ));
        try expect(app.tester.hasText("Exported 3 messages."));
    }
    const stat = try app.tmp.dir.statFile(io, "chat.txt", .{});
    if (@import("builtin").os.tag != .windows) try expectEqual(0o600, stat.permissions.toMode() & 0o777);
    try app.click("Done");
    try expect(!chat.isOpen());
}

test "encrypted history is exported decrypted, with edits and deletions, and fills no cache" {
    if (!Inbox.Crypto.enabled) return error.SkipZigTest;
    const secret = client_tests.rooms[0].id;
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    var a: client_tests.Party = undefined;
    var b: client_tests.Party = undefined;
    try hub.register("@alice:matrix.test", "A");
    try a.start(&hub.server, "@alice:matrix.test", "A", false);
    defer a.deinit();
    try hub.register("@bob:matrix.test", "B");
    try b.start(&hub.server, "@bob:matrix.test", "B", false);
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    try a.send(secret, "stale words"); // $event0
    try a.send(secret, "deleted words"); // $event1
    try a.expectOutcome(.{ .send_relation = .{ .room_id = secret, .kind = .{ .edit = .{ .event_id = "$event0", .msgtype = "m.text" } }, .body = "last words" } }, .sent);
    // Without its content, nobody could tell later that the deleted event was a message.
    try b.sync(2);
    try a.expectOutcome(.{ .redact_event = .{ .room_id = secret, .event_id = "$event1" } }, .sent);
    // One can be under way since before the deletion.
    try b.sync(2);

    const cached = b.worker.crypto.cache.count();
    var chat: ExportChat = .{ .room = try std.heap.c_allocator.dupe(u8, secret), .format = .txt, .scope = .all, .metadata = false };
    defer chat.close(io);
    const path = try std.fs.path.join(std.testing.allocator, &.{ b.root, "secret.txt" });
    defer std.testing.allocator.free(path);
    chat.exportToPath(.{ .io = io, .root = b.root, .session = &b.session, .worker = &b.worker, .rooms = b.worker.rooms.items, .loaded = null }, path);
    const result = chat.future.?.await(io);
    try expectEqual(ExportChat.Counts{ .messages = 2, .unreadable = 0 }, result.done);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(text);
    try expect(std.mem.endsWith(u8, text, ": last words (edited)\n@alice:matrix.test: Message deleted\n"));
    try expect(std.mem.find(u8, text, "stale") == null and std.mem.find(u8, text, "deleted words") == null);
    try expectEqual(cached, b.worker.crypto.cache.count());
}

test "a file that cannot be written is told, and leaves nothing behind" {
    var app: App = undefined;
    try app.start(null, "");
    defer app.deinit();
    const chat = &app.state.workspace.export_chat;
    app.state.workspace.room_menu.open(&app.tester.ctx, room_id);
    app.frame();
    try app.click("Export chat…");
    try expect(chat.isOpen());
    try std.testing.expectError(error.FileNotFound, exported(&app, "missing/chat.html"));
    try expectEqual(Inbox.Action.Failure.Kind.file, chat.result.?.failed);
    // Closing stops an export that runs.
    const path = try std.fs.path.join(std.testing.allocator, &.{ app.root, "stopped.html" });
    defer std.testing.allocator.free(path);
    chat.exportToPath(environment(&app), path);
    chat.close(io);
    try expect(!chat.isOpen() and chat.job == null);
}
