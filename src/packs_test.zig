//! Headless user flows of the pages that make packs of custom emojis and stickers, against the loopback
//! homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const relations = @import("relations_test.zig");
const polls = @import("polls_test.zig");
const App = relations.App;
const contains = App.expectContains;
const find = polls.find;
const press = polls.press;
const plain = relations.plain;
const other = relations.other;
const bob = relations.bob;
const alice = "@alice:matrix.test";
const space = "!space:matrix.test";
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;

const own_path = "user/%40alice%3Amatrix.test/account_data/im.ponies.user_emotes";

/// Makes files with these names, and gives their paths.
const Files = struct {
    dir: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: Text,

    fn init(self: *Files) !void {
        self.arena = .init(gpa);
        self.dir = std.testing.tmpDir(.{});
        self.root = try self.dir.dir.realPathFileAlloc(io, ".", self.arena.allocator());
    }

    fn deinit(self: *Files) void {
        self.dir.cleanup();
        self.arena.deinit();
    }

    fn put(self: *Files, name: Text, bytes: Text) !Text {
        try self.dir.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn picture(self: *Files, name: Text) !Text {
        var pixels: [16 * 8 * 4]u8 = @splat(0x7f);
        return self.put(name, try ui.png.encode(self.arena.allocator(), .{ .bytes = &pixels, .width = 16, .height = 8 }));
    }
};

fn waitIdle(app: *App) !void {
    for (0..4000) |_| {
        app.tester.settle(0.05);
        if (app.state.workspace.pack_editor.running == null) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.StillRunning;
}

/// What the server has for the pack of the account.
fn ownPack(app: *App) !Text {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    return std.json.Stringify.valueAlloc(app.hub.arena.allocator(), app.hub.account_data.get(own_path) orelse return error.NoPack, .{});
}

fn setOwnPack(app: *App, content: Text) !void {
    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const a = app.hub.arena.allocator();
    try app.hub.account_data.put(a, own_path, try std.json.parseFromSliceLeaky(std.json.Value, a, content, .{ .allocate = .alloc_always }));
}

fn retype(app: *App, text: Text) void {
    const t = &app.tester;
    app.state.workspace.pack_editor.name.set("");
    app.state.workspace.pack_editor.name.focus();
    app.frame();
    t.typeText(text);
    app.frame();
}

/// The choice in the form, and not the one for new pictures over it.
fn pressLast(t: *ui.Tester, label: Text) !void {
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, t.ctx.alloc(), &elements);
    var rect: ?ui.Rect = null;
    for (elements.items) |element| if (std.mem.eql(u8, element.label, label)) {
        rect = element.rect;
    };
    const at = rect orelse return error.MissingButton;
    t.click(at.x + at.w / 2, at.y + at.h / 2);
    t.ctx.changed = true;
    t.settle(0.1);
}

test "a first pack is made from the empty picker, and its picture is there to choose" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    var files: Files = undefined;
    try files.init();
    defer files.deinit();
    const t = &app.tester;
    const editor = &app.state.workspace.pack_editor;
    const worker = &app.state.workspace.worker;

    try press(t, "Insert emoji");
    try app.click("Custom emoji");
    try app.waitText("Neither your account nor this room has a pack with any. Add pictures of your own to use them here.");
    try app.click("Add emoji");
    try app.waitText("No emojis yet");
    // They are for what the picker showed.
    try expectEqual(.emojis, editor.tab);

    const paths = [_]Text{ try files.picture("party cat.png"), try files.put("notes.png", "no picture"), try files.picture("wave.png") };
    editor.add(worker, null, "", null, &paths);
    try app.waitText(":party_cat:");
    try app.waitText(":wave:");
    try waitIdle(&app);
    // The one that failed does not keep the next one back.
    try expect(t.containsText("notes.png cannot be read, or is no PNG, JPEG, GIF or WebP picture."));
    try expect(t.containsText("Added 2 pictures."));
    try expectEqual(2, app.hub.count("/media/v3/upload"));
    // Its name says what is in it, and is only for the user.
    try expectEqual(0, app.hub.count("upload?filename"));
    const pack = try ownPack(&app);
    try contains(pack, "\"party_cat\":{\"url\":\"mxc://matrix.test/media0\",\"info\":{\"mimetype\":\"image/png\"");
    try contains(pack, "\"w\":16,\"h\":8},\"usage\":[\"emoticon\"]}");

    try app.click("Close");
    try press(t, "Insert emoji");
    try app.waitText("Your pack");
    try press(t, "party_cat");
    try std.testing.expectEqualStrings(":party_cat: ", app.state.workspace.draftFor(plain).?.text());
    // The way there stays once the pack has some.
    try press(t, "Insert emoji");
    try app.click("Stickers");
    try app.click("Add sticker");
    // Those are emojis.
    try app.waitText("No stickers yet");
    try expect(!t.hasText(":wave:"));
    try expectEqual(.stickers, editor.tab);
}

test "a picture is renamed, changed and removed, and what other apps wrote stays" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try setOwnPack(&app,
        \\{"org.x":1,"pack":{"display_name":"Cats","attribution":"me"},"images":{"cat":{"url":"mxc://matrix.test/a","body":"A cat","org.y":true},"dog":{"url":"mxc://matrix.test/b"}}}
    );
    ws.settings.is_open = true;
    ws.settings.tab = .packs;
    try app.waitText("Cats");
    try app.waitText("2 emojis");

    try press(t, "Change cat");
    // No name of this kind can be typed.
    retype(&app, "a cat");
    try expect(t.containsText("A shortcode is short, and has no spaces or colons."));
    try app.click("Save");
    try expectEqual(0, app.hub.count("PUT /_matrix/client/v3/" ++ own_path));
    // Escape leaves only the form.
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try expect(ws.settings.is_open and ws.pack_editor.form == .none);

    try press(t, "Change cat");
    retype(&app, "dog");
    try app.click("Save");
    try app.waitText("That did not work: another picture has this name");
    try expectEqual(.emojis, ws.pack_editor.tab);
    retype(&app, ":kitty:");
    try pressLast(t, "Sticker");
    try app.click("Save");
    try app.waitText(":kitty:");
    try waitIdle(&app);
    try std.testing.expectEqualStrings(
        \\{"org.x":1,"pack":{"display_name":"Cats","attribution":"me"},"images":{"kitty":{"url":"mxc://matrix.test/a","body":"A cat","org.y":true,"usage":["sticker"]},"dog":{"url":"mxc://matrix.test/b"}}}
    , try ownPack(&app));

    try press(t, "Remove dog");
    try app.waitText("Remove :dog: from the pack? Messages that were sent with it keep it.");
    try app.click("Keep");
    try expect(t.hasText(":dog:"));
    try press(t, "Remove dog");
    try app.click("Remove");
    try app.waitGone(":dog:");
    try app.waitText("1 sticker");
    // Each page has only what it is about, and says what a new picture becomes.
    try expect(t.hasText("Add stickers…"));
    try app.click("Emojis (0)");
    try expect(!t.hasText(":kitty:") and t.hasText("0 emojis") and t.hasText("Add emojis…"));
    try app.click("Stickers (1)");

    try press(t, "Rename pack");
    retype(&app, "Pets");
    t.key(.enter);
    try app.waitText("Pets");
    try waitIdle(&app);
    try contains(try ownPack(&app), "\"pack\":{\"display_name\":\"Pets\",\"attribution\":\"me\"}");

    // A failure stays with what was tried.
    app.hub.fault = .{ .match = "PUT /_matrix/client/v3/" ++ own_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"no\"}" };
    try press(t, "Remove kitty");
    try app.click("Remove");
    try app.waitText("That did not work: not allowed");
    try expect(t.hasText(":kitty:"));
}

test "limits of the server end the queue or only skip the file" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    var files: Files = undefined;
    try files.init();
    defer files.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    ws.settings.is_open = true;
    ws.settings.tab = .packs;
    const paths = [_]Text{ try files.picture("one.png"), try files.picture("two.png"), try files.picture("three.png") };
    app.hub.fault = .{ .match = "/media/v3/upload", .status = "413 Payload Too Large", .body = "{\"errcode\":\"M_TOO_LARGE\",\"error\":\"no\"}" };
    ws.pack_editor.add(&ws.worker, null, "", null, &paths);
    try app.waitText(":three:");
    try waitIdle(&app);
    try expect(t.containsText("one.png is too large. The limit is 8 MB, and your server may allow less."));
    try expect(t.containsText("Added 2 pictures."));

    app.hub.fault = .{ .match = "PUT /_matrix/client/v3/" ++ own_path, .status = "413 Payload Too Large", .body = "{\"errcode\":\"M_TOO_LARGE\",\"error\":\"no\"}" };
    ws.pack_editor.add(&ws.worker, null, "", null, &paths);
    try waitIdle(&app);
    try expect(t.containsText("one.png was not added: the pack is full"));
    // The next ones are not even uploaded.
    try expectEqual(4, app.hub.count("/media/v3/upload"));
}

test "a room has packs of its own, which only those with the power change" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    var files: Files = undefined;
    try files.init();
    defer files.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.hub.setState(plain, "im.ponies.room_emotes", "", bob, "{\"images\":{\"here\":{\"url\":\"mxc://matrix.test/a\"}}}");
    ws.manage(plain, .packs);
    try app.waitText(":here:");
    try app.waitText("Your role does not allow changes here.");
    try expect(find(t, "Change here") == null and !t.hasText("Add emojis…"));

    // The stable type stays the stable type, and the state key what it is.
    try app.hub.setState(other, "m.room.image_pack", "set/1", bob, "{\"org.x\":1,\"images\":{\"far\":{\"url\":\"mxc://matrix.test/b\"}}}");
    ws.manage(other, .packs);
    try app.waitText(":far:");
    ws.pack_editor.tab = .stickers;
    ws.pack_editor.add(&ws.worker, other, "set/1", null, &.{try files.picture("far.png")});
    try app.waitText(":far-2:");
    try waitIdle(&app);
    try expectEqual(1, app.hub.count("PUT /_matrix/client/v3/rooms/%21other%3Amatrix.test/state/m.room.image_pack/set%2F1"));

    // Another pack gets a name, and a state key that no other one has.
    try app.click("New pack…");
    ws.pack_editor.add(&ws.worker, other, "new", "Dogs", &.{try files.picture("rex.png")});
    try app.waitText("Dogs");
    try app.waitText(":rex:");
    try waitIdle(&app);
    try expectEqual(1, app.hub.count("PUT /_matrix/client/v3/rooms/%21other%3Amatrix.test/state/im.ponies.room_emotes/new"));
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try expect(ws.managed_id != null);
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try expect(ws.managed_id == null);
}

test "the pack of a Space can be used in its rooms, and nowhere else" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = space, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(space, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(space, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(space, "m.space.child", plain, alice, "{\"via\":[\"matrix.test\"]}");
    try app.hub.setState(space, "im.ponies.room_emotes", "", alice, "{\"images\":{\"leaf\":{\"url\":\"mxc://matrix.test/a\"}}}");
    try app.hub.setState(space, "m.room.name", "", alice, "{\"name\":\"Garden\"}");
    const ws = &app.state.workspace;
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const spaces = ws.worker.rooms.spaces;
        if (spaces.len == 1 and spaces[0].room.packs.len == 1 and spaces[0].contains(plain)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoSpace;
    ws.draftFor(plain).?.focus();
    app.frame();
    app.enter("a :leaf:");
    try contains(try app.sent(2), "data-mx-emoticon src=\\\"mxc://matrix.test/a\\\"");
    try app.open(other);
    _ = app.draft(other);
    ws.draftFor(other).?.focus();
    app.frame();
    app.enter("b :leaf:");
    const content = try app.sent(3);
    try contains(content, "b :leaf:");
    try expect(std.mem.find(u8, content, "data-mx-emoticon") == null);

    ws.manage(space, .packs);
    try app.waitText("This Space · All its rooms");
    try app.waitText("Shared by everyone in this Space and its rooms. Turn on “Use in all rooms” on any pack to carry it to other chats too.");
    try app.waitText(":leaf:");
}

test "any member can toggle a room pack for all rooms and manage it from Settings" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    // A room pack where Alice cannot edit room state, plus a pre-existing unrelated legacy entry.
    try app.hub.setState(plain, "m.room.name", "", bob, "{\"name\":\"Lobby\"}");
    try app.hub.setState(plain, "im.ponies.room_emotes", "club", bob, "{\"pack\":{\"display_name\":\"Club\"},\"images\":{\"wave\":{\"url\":\"mxc://matrix.test/w\"}}}");
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        const a = app.hub.arena.allocator();
        try app.hub.account_data.put(
            a,
            "user/%40alice%3Amatrix.test/account_data/im.ponies.emote_rooms",
            try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"org.keep\":1,\"rooms\":{\"!keep:matrix.test\":{\"x\":{}}}}", .{ .allocate = .alloc_always }),
        );
    }

    ws.manage(plain, .packs);
    try app.waitText("This room");
    try app.waitText("Club");
    try app.waitText("Your role does not allow changes here.");
    try app.waitText("Use in all rooms");
    // Even without permission to edit the room pack, Alice can turn it on for all rooms.
    try press(t, "Use Club in all rooms");
    try app.waitText("Enabled on your profile — available in every chat.");
    try waitIdle(&app);

    // Close room settings cleanly via Escape and verify Club shows up in another room's picker.
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try expect(ws.managed_id == null);
    try app.open(other);
    try press(t, "Insert emoji");
    try app.click("Custom emoji");
    try app.waitText("Club");
    try expect(t.hasText("All rooms"));
    try press(t, "wave");
    try std.testing.expectEqualStrings(":wave: ", ws.draftFor(other).?.text());

    // Open Settings -> Emojis and stickers: Club appears under "From rooms and Spaces" with source room.
    ws.settings.is_open = true;
    ws.settings.tab = .packs;
    try app.waitText("Profile · All rooms");
    try app.waitText("From rooms and Spaces");
    try app.waitText("Club");
    try expect(t.hasText("From Lobby"));

    // A failure when turning off a global pack displays only once.
    app.hub.fault = .{ .match = "PUT /_matrix/client/v3/user/%40alice%3Amatrix.test/account_data/im.ponies.emote_rooms", .status = "500 Internal Server Error", .body = "{}" };
    try press(t, "Use Club (Lobby) in all rooms");
    try app.waitText("That did not work: server error");
    try waitIdle(&app);
    var matches: usize = 0;
    for (t.ctx.nodes.items) |node| switch (node.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, "That did not work: server error")) {
            matches += 1;
        },
        else => {},
    };
    try expectEqual(1, matches);

    // Turning it off succeeds and leaves unrelated account_data entries intact.
    app.hub.fault = null;
    try press(t, "Use Club (Lobby) in all rooms");
    try app.waitGone("Club");
    try waitIdle(&app);

    app.hub.mutex.lockUncancelable(io);
    defer app.hub.mutex.unlock(io);
    const saved = try std.json.Stringify.valueAlloc(
        app.hub.arena.allocator(),
        app.hub.account_data.get("user/%40alice%3Amatrix.test/account_data/im.ponies.emote_rooms").?,
        .{},
    );
    try std.testing.expectEqualStrings("{\"org.keep\":1,\"rooms\":{\"!keep:matrix.test\":{\"x\":{}}}}", saved);
}

test "global pack toggle uses stable m.image_pack.rooms on fresh accounts and keeps open edit drafts" {
    var app: App = undefined;
    try app.start(1280);
    defer app.deinit();
    const t = &app.tester;
    const ws = &app.state.workspace;
    try app.hub.setState(other, "m.room.image_pack", "set", bob, "{\"pack\":{\"display_name\":\"Party\"},\"images\":{\"yay\":{\"url\":\"mxc://matrix.test/y\"}}}");
    ws.manage(other, .packs);
    try app.waitText("Party");

    // Start renaming the pack, then toggle global availability while the draft is still open.
    // The pack shows before it is known what the user may do.
    try polls.waitFor(t, "Rename pack");
    try press(t, "Rename pack");
    retype(&app, "Party Draft");
    try press(t, "Use Party in all rooms");
    try app.waitText("Enabled on your profile — available in every chat.");
    try waitIdle(&app);
    // The open rename form and draft text must survive the global toggle.
    try expect(ws.pack_editor.form == .title);
    try std.testing.expectEqualStrings("Party Draft", ws.pack_editor.name.text());
    // Fresh account writes the Matrix v1.19 stable event type.
    try expectEqual(1, app.hub.count("PUT /_matrix/client/v3/user/%40alice%3Amatrix.test/account_data/m.image_pack.rooms"));

    // A failing global toggle also preserves the open edit draft.
    app.hub.fault = .{ .match = "PUT /_matrix/client/v3/user/%40alice%3Amatrix.test/account_data/m.image_pack.rooms", .status = "500 Internal Server Error", .body = "{}" };
    try press(t, "Use Party in all rooms");
    try app.waitText("That did not work: server error");
    try waitIdle(&app);
    try expect(ws.pack_editor.form == .title);
    try std.testing.expectEqualStrings("Party Draft", ws.pack_editor.name.text());
}
