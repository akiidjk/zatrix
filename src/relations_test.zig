//! Headless user flows of replies, edits, reactions, redactions, threads and earlier history against the loopback
//! homeserver, which stores what it gets and returns it through sync.
const std = @import("std");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const MessageText = @import("ui/MessageText.zig");
const TestHomeserver = @import("client/TestHomeserver.zig");
const gpa = std.heap.c_allocator;
const io = std.testing.io;
const Text = []const u8;

const alice = "@alice:matrix.test";
pub const bob = "@bob:matrix.test";
pub const plain = "!plain:matrix.test";
const secret = "!secret:matrix.test";
pub const other = "!other:matrix.test";

pub const App = struct {
    hub: TestHomeserver,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    state: desktop.State,
    tester: ui.Tester,

    /// Signs in and opens a plain room that holds one message of bob.
    pub fn start(self: *App, width: f32) !void {
        try self.startLimited(width, null, .{});
        errdefer self.deinit();
        try self.waitText("from bob");
    }

    /// With a limit, older messages of bob come first, and the first sync leaves out what exceeds it.
    pub fn startLimited(self: *App, width: f32, first_sync_limit: ?usize, history: struct { status: ?Text = null, body: Text = "{}", unseen: usize = 0 }) !void {
        try self.hub.start(&.{
            .{ .id = plain, .encrypted = false, .members = &.{ alice, bob } },
            .{ .id = secret, .encrypted = true, .members = &.{ alice, bob } },
            .{ .id = other, .encrypted = false, .members = &.{ alice, bob } },
        });
        try self.hub.register(alice, "A");
        // bob runs the plain room, so alice may delete only her own messages there.
        try self.hub.setState(plain, "m.room.create", "", bob, "{\"room_version\":\"11\"}");
        try self.hub.setState(plain, "m.room.power_levels", "", bob, "{\"users\":{\"" ++ bob ++ "\":100}}");
        self.hub.first_sync_limit = first_sync_limit;
        if (history.status) |status| self.hub.fault = .{ .match = "/messages?", .status = status, .body = history.body };
        if (first_sync_limit != null) {
            inline for (.{ "oldest", "older", "old" }) |body| try self.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"" ++ body ++ "\"}");
        }
        for (0..history.unseen) |_| try self.hub.receive(plain, bob, "org.example.unseen", "{}");
        try self.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"from bob\"}");
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.state = .{ .io = io, .data_root = self.root };
        try self.tester.init(std.testing.allocator, self.state.uiView(), .{ .width = width, .height = 720 });
        try desktop.settleRequest(&self.state, &self.tester);
        var url: [64]u8 = undefined;
        self.state.server.set(try self.hub.server.baseUrl(&url));
        self.state.user.set("alice");
        self.state.password.set("synthetic");
        try self.tester.clickText("Sign in");
        try desktop.settleRequest(&self.state, &self.tester);
        errdefer self.deinit();
        // A narrow window shows the room list first.
        try self.waitText(plain);
        if (width < 780) try self.click(plain) else try self.open(plain);
    }

    pub fn deinit(self: *App) void {
        self.tester.deinit();
        self.state.deinit();
        self.hub.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn receiveEvent(self: *App, room: Text, transaction_id: Text, json: Text) !void {
        // Sync must see the event and advance its cursor in the same response.
        self.hub.mutex.lockUncancelable(io);
        defer self.hub.mutex.unlock(io);
        const arena = self.hub.arena.allocator();
        try self.hub.events.append(arena, .{
            .room = room,
            .transaction_id = transaction_id,
            .value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}),
        });
    }

    pub fn open(self: *App, room: Text) !void {
        self.state.workspace.pending_select = try gpa.dupe(u8, room);
        self.frame();
    }

    pub fn frame(self: *App) void {
        self.tester.ctx.changed = true;
        self.tester.settle(0.1);
    }

    pub fn waitText(self: *App, text: Text) !void {
        // Generous: the machine that runs the tests may be busy.
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("missing text: {s}\n", .{text});
        return error.TextTimeout;
    }

    pub fn waitGone(self: *App, text: Text) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (!self.tester.hasText(text)) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("text stays: {s}\n", .{text});
        return error.TextTimeout;
    }

    /// How often a text is on the screen.
    pub fn shown(self: *App, text: Text) usize {
        var n: usize = 0;
        for (self.tester.ctx.nodes.items) |node| {
            if (node.content == .text and std.mem.eql(u8, node.content.text.str, text)) n += 1;
        }
        return n;
    }

    /// Waits until the synced messages show all that was done.
    pub fn settled(self: *App) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.state.workspace.message_actions.ops.items.len == 0) return;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.NotSettled;
    }

    pub fn click(self: *App, label: Text) !void {
        try self.tester.clickText(label);
        self.frame();
    }

    /// Where the message says this. The list of rooms says it too, for a thread that it started.
    fn place(self: *App, body: Text) ?ui.Rect {
        next: for (self.tester.ctx.nodes.items) |node| {
            if (node.content != .text or !std.mem.eql(u8, node.content.text.str, body)) continue;
            for (self.tester.ctx.a11y_items.items) |item| {
                if (!std.mem.startsWith(u8, item.label, "Thread ") or !std.mem.eql(u8, item.label["Thread ".len..], body)) continue;
                const row = self.tester.ctx.rects.get(item.id) orelse continue;
                if (row.contains(.{ .x = node.rect.x + node.rect.w / 2, .y = node.rect.y + node.rect.h / 2 })) continue :next;
            }
            return node.rect;
        }
        return null;
    }

    pub fn hover(self: *App, body: Text) !void {
        const at = self.place(body) orelse return error.MissingMessage;
        self.tester.moveTo(at.x + at.w / 2, at.y + at.h / 2);
        self.frame();
    }

    /// The actions button of the message whose text is `body`. Only the keyboard makes it visible.
    pub fn trigger(self: *App, body: Text) !ui.Rect {
        const at = self.place(body) orelse return error.MissingMessage;
        var best: ?ui.Rect = null;
        for (self.tester.ctx.a11y_items.items) |item| {
            if (!std.mem.eql(u8, item.label, "Message actions")) continue;
            const rect = self.tester.ctx.rects.get(item.id) orelse continue;
            if (best == null or @abs(rect.y - at.y) < @abs(best.?.y - at.y)) best = rect;
        }
        const found = best orelse return error.MissingActions;
        // Its own row, not the one above or below.
        if (@abs(found.y - at.y) > 40) return error.MissingActions;
        return found;
    }

    /// Waits until sync returned the message, which is when it has actions.
    pub fn synced(self: *App, body: Text) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.trigger(body)) |_| return else |_| {}
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.TextTimeout;
    }

    pub fn actions(self: *App, body: Text) !void {
        _ = try self.trigger(body);
        try self.useTool(body, "More actions");
    }

    /// The button with this name in the bar over the message under the pointer.
    pub fn tool(self: *App, label: Text) ?ui.Rect {
        for (self.tester.ctx.a11y_items.items) |item| {
            if (std.mem.eql(u8, item.label, label)) return self.tester.ctx.rects.get(item.id);
        }
        return null;
    }

    pub fn press(self: *App, label: Text) !void {
        const at = self.tool(label) orelse return error.MissingButton;
        self.tester.click(at.x + at.w / 2, at.y + at.h / 2);
        self.frame();
    }

    /// The look of the button with this name.
    pub fn styleOf(self: *App, label: Text) !@TypeOf(self.tester.ctx.nodes.items[0].style) {
        for (self.tester.ctx.a11y_items.items) |item| {
            if (!std.mem.eql(u8, item.label, label)) continue;
            for (self.tester.ctx.nodes.items) |node| if (node.id == item.id) return node.style;
        }
        return error.MissingButton;
    }

    pub fn useTool(self: *App, body: Text, label: Text) !void {
        try self.hover(body);
        const rect = self.tool(label) orelse return error.MissingTool;
        self.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.frame();
    }

    pub fn act(self: *App, body: Text, label: Text) !void {
        try self.actions(body);
        // The menu is over everything, so it comes last. The thread composer has a "Reply" too.
        var found: ?ui.Rect = null;
        for (self.tester.ctx.nodes.items) |node| {
            if (node.content == .text and std.mem.eql(u8, node.content.text.str, label)) found = node.rect;
        }
        const rect = found orelse return error.MissingEntry;
        self.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.frame();
    }

    pub fn enter(self: *App, text: Text) void {
        self.tester.typeText(text);
        self.tester.key(.enter);
        self.frame();
    }

    pub fn draft(self: *App, room: Text) *ui.TextBuffer {
        return self.state.workspace.draftFor(room).?;
    }

    /// Waits for the server to hold `count` events and returns the content of the last.
    pub fn sent(self: *App, count: usize) !Text {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            self.hub.mutex.lockUncancelable(io);
            defer self.hub.mutex.unlock(io);
            if (self.hub.events.items.len >= count) {
                try std.testing.expectEqual(count, self.hub.events.items.len);
                const content = self.hub.events.items[count - 1].value.object.get("content").?;
                return std.json.Stringify.valueAlloc(self.hub.arena.allocator(), content, .{});
            }
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        return error.NothingSent;
    }

    pub fn waitRequests(self: *App, path: Text, count: usize) !void {
        for (0..4000) |_| {
            self.tester.settle(0.05);
            if (self.hub.count(path) >= count) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try std.testing.expectEqual(count, self.hub.count(path));
    }

    pub fn expectContains(content: Text, part: Text) !void {
        if (std.mem.find(u8, content, part) != null) return;
        std.debug.print("{s} not in {s}\n", .{ part, content });
        return error.TestExpectedContent;
    }
};

test "reply: Escape cancels and keeps the draft, sending clears it and the sync shows the quote" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();

    app.draft(plain).set("half written");
    try app.act("from bob", "Reply");
    try std.testing.expect(app.tester.hasText("Replying to " ++ bob));
    app.tester.key(.escape);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(!app.tester.hasText("Replying to " ++ bob));
    try std.testing.expectEqualStrings("half written", app.draft(plain).text());

    try app.act("from bob", "Reply");
    app.draft(plain).set("");
    app.enter("answer");
    const content = try app.sent(2);
    try App.expectContains(content, "\"m.in_reply_to\":{\"event_id\":\"$event0\"}");
    try App.expectContains(content, "\"user_ids\":[\"" ++ bob ++ "\"]");
    try app.waitText("answer");
    try app.waitGone("Replying to " ++ bob);
    try std.testing.expectEqualStrings("", app.draft(plain).text());
}

test "edit: ArrowUp edits the last own message, the room draft survives, Save replaces it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    _ = try app.sent(2);
    try app.synced("mine");
    // Another user's message offers no edit and no delete.
    try app.actions("from bob");
    try std.testing.expect(!app.tester.hasText("Edit") and !app.tester.hasText("Delete"));
    app.tester.key(.escape);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();

    // With text in the composer, ArrowUp moves the caret and nothing else.
    app.draft(plain).set("next");
    app.draft(plain).focus();
    app.frame();
    app.tester.key(.up);
    app.frame();
    try std.testing.expect(!app.tester.hasText("Editing message"));

    app.draft(plain).set("");
    app.frame();
    app.tester.key(.up);
    app.frame();
    try std.testing.expect(app.tester.hasText("Editing message"));
    try std.testing.expectEqualStrings("mine", app.state.workspace.message_actions.edit_buffer.text());
    try app.click("Cancel");
    try std.testing.expect(!app.tester.hasText("Editing message"));

    app.draft(plain).set("next");
    try app.act("mine", "Edit");
    app.enter(" indeed");
    const content = try app.sent(3);
    try App.expectContains(content, "\"body\":\"* mine indeed\"");
    try App.expectContains(content, "\"rel_type\":\"m.replace\",\"event_id\":\"$event1\"");
    try app.waitText("mine indeed");
    try app.waitText("(edited)");
    try app.waitGone("Editing message");
    try std.testing.expectEqualStrings("next", app.draft(plain).text());
}

test "an edit that leaves no text asks whether to delete the message" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    _ = try app.sent(2);
    try app.synced("mine");
    app.draft(plain).set("next");
    const actions = &app.state.workspace.message_actions;

    try app.act("mine", "Edit");
    actions.edit_buffer.set(" \n");
    app.enter("");
    try app.waitText("Delete this message?");
    // Kept, it can still be edited.
    try app.click("Keep");
    try std.testing.expect(app.tester.hasText("Editing message") and !app.tester.hasText("Delete this message?"));
    try std.testing.expectEqual(0, app.hub.count("/redact/"));

    try app.click("Save");
    try app.click("Delete message");
    try app.waitGone("Editing message");
    try app.waitGone("mine");
    for (0..2000) |_| {
        if (app.hub.count("/redact/") == 1) break;
        app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(1, app.hub.count("/redact/"));
    try std.testing.expectEqualStrings("next", app.draft(plain).text());
}

test "a failed reply keeps its text, and Retry reuses the transaction" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    // The server has the reply, so a sync before Retry would settle it.
    app.hub.hold_target = "/sync";
    app.hub.hold_request.store(true, .release);
    defer app.hub.hold_request.store(false, .release);
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "502 Bad Gateway", .after = true };
    try app.act("from bob", "Reply");
    app.enter("kept");
    try app.waitText("Could not send reply: server error");
    // The timeline has the text, so the composer is free for another.
    try std.testing.expect(app.tester.hasText("kept") and app.tester.hasText("Failed to send"));
    try std.testing.expect(!app.tester.hasText("Replying to " ++ bob));
    try app.click("Retry");
    try std.testing.expect(!app.tester.hasText("Could not send reply: server error"));
    try app.waitRequests("/send/m.room.message/", 2);
    _ = try app.sent(2);
    try std.testing.expectEqualStrings("", app.draft(plain).text());
}

test "react adds once from the fixed set, and its pill removes the own reaction" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try App.expectContains(try app.sent(2), "\"rel_type\":\"m.annotation\",\"event_id\":\"$event0\",\"key\":\"👍\"");
    try app.waitText("👍 1");
    try app.click("👍 1");
    try app.waitGone("👍 1");
    try App.expectContains(try app.sent(3), "\"redacts\":\"$event1\"");

    // Someone else's reaction is joined by pressing its pill.
    try app.receiveEvent(plain, "B/1",
        \\{"type":"m.reaction","sender":"@bob:matrix.test","event_id":"$bobs","origin_server_ts":2,"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$event0","key":"🎉"}}}
    );
    try app.waitText("🎉 1");
    try app.click("🎉 1");
    try app.waitText("🎉 2");
}

test "the menu of a message floats at the pointer, copies its text, link and ID, and walks with the arrows" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const before = t.findText("from bob").?;
    t.secondaryClick(before.x + 5, before.y + 5);
    app.frame();
    const entry = t.findText("Copy text") orelse return error.MissingMenu;
    try std.testing.expect(entry.x > before.x and entry.x < before.x + 60);
    try std.testing.expectEqual(before.y, t.findText("from bob").?.y);
    try app.click("Copy text");
    try std.testing.expectEqualStrings("from bob", t.clipboard.items);
    try std.testing.expect(!app.state.workspace.message_actions.isFloating());
    try app.act("from bob", "Copy message link");
    try std.testing.expectEqualStrings("https://matrix.to/#/%21plain%3Amatrix.test/%24event0?via=matrix.test", t.clipboard.items);
    try app.act("from bob", "Copy message ID");
    try std.testing.expectEqualStrings("$event0", t.clipboard.items);

    // Near the lower right corner it stays in the window.
    try app.actions("from bob");
    app.state.workspace.message_actions.menu_at = .{ .x = 1155, .y = 715, .w = 0, .h = 0 };
    app.frame();
    const last = t.findText("Copy message ID").?;
    try std.testing.expect(last.x + last.w < 1160 and last.y + last.h < 720);

    // Down, down: "Add reaction", then "Reply".
    t.key(.down);
    t.key(.down);
    t.key(.enter);
    app.frame();
    try std.testing.expect(t.hasText("Replying to " ++ bob));
    // Escape closes the menu only.
    try app.actions("from bob");
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(!t.hasText("Copy text") and t.hasText("Replying to " ++ bob));
}

test "every emoji is a reaction away, by name, with a skin tone, and the last one used comes first" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try app.useTool("from bob", "Add reaction");
    // Most of the emojis are not built, as they are out of view.
    try std.testing.expect(t.ctx.nodes.items.len < 1500);
    try std.testing.expect(t.hasText("Smileys & Emotion") and !t.hasText("🇮🇹"));
    t.typeText("flag italy");
    app.frame();
    t.key(.enter);
    app.frame();
    try App.expectContains(try app.sent(2), "\"key\":\"🇮🇹\"");
    try app.waitText("🇮🇹 1");

    // Now it is offered in the menu.
    try app.actions("from bob");
    try app.waitText("🇮🇹");
    try app.click("Add reaction");
    const tone = app.tool("Skin tone") orelse return error.MissingTone;
    t.click(tone.x + 5, tone.y + 5);
    app.frame();
    const dark = app.tool("Dark skin tone") orelse return error.MissingTone;
    t.click(dark.x + 5, dark.y + 5);
    app.frame();
    try app.click("👍🏿");
    try app.waitText("👍🏿 1");

    // A category scrolls to its emojis.
    try app.useTool("from bob", "Add reaction");
    try app.click("🏁");
    app.frame();
    try std.testing.expect(t.hasText("🏳️‍🌈"));
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(!t.hasText("🏳️‍🌈"));
}

test "the emojis used most come first in the menu and the picker, from every device and after a restart" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const picker = &app.state.workspace.message_actions.picker;
    const key = "user/%40alice%3Amatrix.test/account_data/io.element.recent_emoji";
    const firsts = struct {
        fn are(p: *const @TypeOf(picker.*), wanted: []const Text) bool {
            var buffer: [6]u16 = undefined;
            const all = @import("ui/Emoji.zig").all();
            for (wanted, p.frequent(&buffer)[0..wanted.len]) |text, id| if (!std.mem.eql(u8, text, all[id].text)) return false;
            return true;
        }
    };
    // Nothing was used yet.
    try std.testing.expect(firsts.are(picker, &.{ "👍", "👎", "❤️" }));

    {
        // What another client of the user wrote, with one that cannot be shown here.
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        const a = app.hub.arena.allocator();
        try app.hub.account_data.put(a, key, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"recent_emoji\":[[\"🚀\",1],[\":odd:\",9],[\"🎉\",4]],\"more\":true}", .{}));
    }
    for (0..4000) |_| {
        app.frame();
        if (picker.account_hash != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoList;
    try std.testing.expect(firsts.are(picker, &.{ "🎉", "🚀", "👍" }));

    try app.actions("from bob");
    app.hub.hold_target = "/account_data/io.element.recent_emoji";
    app.hub.hold_request.store(true, .release);
    defer app.hub.hold_request.store(false, .release);
    try app.click("🚀");
    // At once, before the server knows.
    try std.testing.expect(firsts.are(picker, &.{ "🚀", "🎉" }));
    app.hub.hold_request.store(false, .release);
    try app.waitRequests("PUT /_matrix/client/v3/user/%40alice%3Amatrix.test/account_data/io.element.recent_emoji", 1);
    const stored = blk: {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        break :blk try std.json.Stringify.valueAlloc(app.hub.arena.allocator(), app.hub.account_data.get(key).?, .{});
    };
    try std.testing.expectEqualStrings("{\"recent_emoji\":[[\"🚀\",2],[\":odd:\",9],[\"🎉\",4]],\"more\":true}", stored);
    // The one that was used more often is first again, as on every other device.
    for (0..4000) |_| {
        app.frame();
        if (firsts.are(picker, &.{ "🎉", "🚀" })) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NotCounted;
    try app.actions("from bob");
    try std.testing.expect(t.findText("🎉").?.x < t.findText("👍").?.x);
}

test "the composer inserts an emoji at the caret, in the room and in a thread" {
    for ([_]f32{ 1160, 600 }) |width| {
        var app: App = undefined;
        try app.start(width);
        defer app.deinit();
        const t = &app.tester;
        app.draft(plain).focus();
        app.frame();
        t.typeText("ab");
        t.key(.left);
        app.frame();
        for ([_]Text{ "🎉", "😄" }) |emoji| {
            const button = app.tool("Insert emoji") orelse return error.MissingButton;
            t.click(button.x + 5, button.y + 5);
            app.frame();
            try app.click(emoji);
        }
        try std.testing.expectEqualStrings("a🎉😄b", app.draft(plain).text());
        t.typeText("c");
        app.frame();
        try std.testing.expectEqualStrings("a🎉😄cb", app.draft(plain).text());
        if (width < 780) continue;
        try app.act("from bob", "Create thread");
        // The composer of the panel comes after the one of the room.
        var button: ?ui.Rect = null;
        for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, "Insert emoji")) {
            const rect = t.ctx.rects.get(item.id) orelse continue;
            if (button == null or rect.x > button.?.x) button = rect;
        };
        t.click(button.?.x + 5, button.?.y + 5);
        app.frame();
        try app.click("👀");
        try std.testing.expectEqualStrings("a🎉😄cb", app.draft(plain).text());
        t.key(.enter);
        app.frame();
        try App.expectContains(try app.sent(2), "\"body\":\"👀\"");
    }
}

test "reactions have no fill of their own, and the own one a stronger border" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try app.hub.receive(plain, bob, "m.reaction", "{\"m.relates_to\":{\"rel_type\":\"m.annotation\",\"event_id\":\"$event0\",\"key\":\"🎉\"}}");
    try app.waitText("🎉 1");
    app.tester.moveTo(1, 1);
    app.tester.settle(1);
    const own = try app.styleOf("👍 1");
    const others = try app.styleOf("🎉 1");
    for ([_]@TypeOf(own){ own, others }) |style| try std.testing.expect(style.background == null or style.background.?.a < 0.01);
    try std.testing.expect(!std.meta.eql(own.border, others.border));
}

test "what the user does shows before the server knows, and follows every change of mind" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    // Two texts in a row, without waiting for the first.
    app.draft(plain).focus();
    app.frame();
    for ([_]Text{ "one", "two" }) |text| {
        app.enter(text);
        try std.testing.expectEqual(1, app.shown(text));
        try std.testing.expectEqualStrings("", app.draft(plain).text());
    }
    try App.expectContains(try app.sent(3), "\"body\":\"two\"");
    try app.synced("two");
    try std.testing.expectEqual(1, app.shown("one"));
    try std.testing.expectEqual(1, app.shown("two"));

    // A reaction taken back at once ends up removed on the server.
    const pill = "👍 1";
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try std.testing.expect(app.tester.hasText(pill));
    try app.click(pill);
    try std.testing.expect(!app.tester.hasText(pill));
    try app.waitRequests("/redact/", 1);
    try app.waitGone(pill);
}

test "a reaction that was added, removed and added again before the server answered counts once" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const pill = "👍 1";
    app.hub.hold_target = "/send/m.reaction/";
    app.hub.hold_request.store(true, .release);
    defer app.hub.hold_request.store(false, .release);
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try app.click(pill);
    try std.testing.expect(!app.tester.hasText(pill));
    // The pill is gone, so it comes from the menu again.
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try std.testing.expect(app.tester.hasText(pill));
    app.hub.hold_request.store(false, .release);
    try app.settled();
    try std.testing.expectEqual(1, app.shown(pill));
    try std.testing.expectEqual(1, app.hub.count("/send/m.reaction/"));
    try std.testing.expectEqual(0, app.hub.count("/redact/"));

    // Now each change waits for the one before, and the server has to end with one reaction.
    app.hub.hold_target = "/redact/";
    app.hub.hold_request.store(true, .release);
    try app.click(pill);
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try std.testing.expect(app.tester.hasText(pill));
    app.hub.hold_request.store(false, .release);
    try app.waitRequests("/send/m.reaction/", 2);
    try app.waitRequests("/redact/", 1);
    try app.synced("from bob");
    const reactions = struct {
        fn of(a: *App) []const Inbox.Reaction {
            return a.state.workspace.reader.messages.items[0].reactions;
        }
    }.of;
    for (0..4000) |_| {
        app.tester.settle(0.05);
        const now = reactions(&app);
        if (now.len == 1 and std.mem.eql(u8, now[0].own_event_id orelse "", "$event3")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NoReaction;
    try std.testing.expect(reactions(&app)[0].count == 1 and reactions(&app)[0].reacted_by_me);
    try std.testing.expectEqual(1, app.shown(pill));
    try std.testing.expect(!app.tester.hasText("Message deleted"));
}

test "deleted reactions leave no line in an encrypted room, and deleted messages do without a word about keys" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const cipher = "{\"algorithm\":\"m.megolm.v1.aes-sha2\",\"ciphertext\":\"x\",\"session_id\":\"s\"";
    const target = ",\"m.relates_to\":{\"rel_type\":\"m.annotation\",\"event_id\":\"$event1\",\"key\":\"👍\"}}";
    try app.hub.receive(secret, bob, "m.room.encrypted", cipher ++ "}");
    // No device here has the key, but what it relates to is readable.
    try app.hub.receive(secret, bob, "m.room.encrypted", cipher ++ target);
    try app.open(secret);
    try app.waitText("Encrypted message");
    try std.testing.expectEqual(1, app.shown("Encrypted message"));
    try std.testing.expect(app.tester.hasText("Unable to decrypt"));
    for ([_]Text{ "$event1", "$event2" }) |id| {
        try app.hub.receive(secret, bob, "m.room.redaction", try std.fmt.allocPrint(app.hub.arena.allocator(), "{{\"redacts\":\"{s}\"}}", .{id}));
    }
    try app.waitText("Message deleted");
    try std.testing.expect(!app.tester.hasText("Unable to decrypt"));

    // These come without content. Only the first is known to be a message, as somebody answered it.
    for ([_]Text{ "$gone1", "$gone2" }) |id| {
        try app.receiveEvent(secret, id, try std.fmt.allocPrint(app.hub.arena.allocator(), "{{\"type\":\"m.room.encrypted\",\"sender\":\"" ++ bob ++ "\",\"event_id\":\"{s}\",\"origin_server_ts\":1,\"content\":{{}},\"unsigned\":{{\"redacted_because\":{{}}}}}}", .{id}));
    }
    try app.hub.receive(secret, bob, "m.room.encrypted", cipher ++ ",\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$gone1\"}}}");
    try app.waitText("Encrypted message");
    const messages = app.state.workspace.reader.messages.items;
    try std.testing.expectEqual(3, messages.len);
    try std.testing.expectEqualStrings("$event1", messages[0].event_id.?);
    try std.testing.expectEqualStrings("$gone1", messages[1].event_id.?);
    for (messages[0..2]) |m| try std.testing.expect(m.redacted and m.decrypt_error == null);
}

test "an edit shows at once, and the old text returns when it fails" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    try app.synced("mine");
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "502 Bad Gateway", .after = false };
    app.hub.hold_target = "/send/m.room.message/";
    app.hub.hold_request.store(true, .release);
    defer app.hub.hold_request.store(false, .release);
    try app.act("mine", "Edit");
    app.enter("!");
    try std.testing.expect(app.tester.hasText("mine!"));
    try std.testing.expect(!app.tester.hasText("Editing message"));
    app.hub.hold_request.store(false, .release);
    try app.waitText("Could not save edit: server error");
    try std.testing.expect(app.tester.hasText("mine") and !app.tester.hasText("mine!"));
}

test "a second edit starts from the first, and the older text does not come back" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    try app.synced("mine");
    for ([_]Text{ "!", "?" }) |more| {
        app.draft(plain).focus();
        app.frame();
        app.tester.key(.up);
        app.frame();
        app.enter(more);
    }
    try std.testing.expectEqual(1, app.shown("mine!?"));
    try app.settled();
    try std.testing.expectEqual(1, app.shown("mine!?"));
    try std.testing.expectEqual(0, app.shown("mine!"));
}

test "a failed edit stays when the same message gets a reply" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    try app.synced("mine");
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "502 Bad Gateway" };
    try app.act("mine", "Edit");
    app.enter("!");
    try app.waitText("Could not save edit: server error");
    try app.act("mine", "Reply");
    app.enter("answer");
    try std.testing.expect(app.tester.hasText("Could not save edit: server error"));
}

test "a reply that arrives without its response shows once and as sent" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "502 Bad Gateway", .after = true };
    try app.act("from bob", "Reply");
    app.enter("kept");
    try app.settled();
    try std.testing.expectEqual(1, app.shown("kept"));
    try std.testing.expect(!app.tester.hasText("Failed to send"));
}

test "what the server did without a response counts as done" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    try app.synced("mine");
    app.hub.fault = .{ .match = "/send/m.room.message/", .status = "502 Bad Gateway", .after = true };
    try app.act("mine", "Edit");
    app.enter("!");
    try app.settled();
    try std.testing.expectEqual(1, app.shown("mine!"));

    app.hub.fault = .{ .match = "/send/m.reaction/", .status = "502 Bad Gateway", .after = true };
    try app.act("from bob", "Add reaction");
    {
        // The server answers only after the change of mind.
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.click("👍");
        try app.click("👍 1");
    }
    try app.waitRequests("/redact/", 1);
    try std.testing.expect(!app.tester.hasText("👍 1"));
}

test "a failed thread message offers Retry, also where its thread is not shown" {
    for ([_]f32{ 1160, 600 }) |width| {
        var app: App = undefined;
        try app.start(width);
        defer app.deinit();
        app.hub.fault = .{ .match = "/send/m.room.message/", .status = "502 Bad Gateway" };
        try app.act("from bob", "Create thread");
        if (width > 1000) try app.waitText("No replies yet");
        app.enter("lost");
        try app.waitText("Could not send to thread: server error");
        try std.testing.expectEqual(1, app.shown("Could not send to thread: server error"));
        try app.click("Retry");
        try App.expectContains(try app.sent(2), "\"body\":\"lost\"");
    }
}

test "leaving the room loses neither a change of mind nor a sent reply" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.act("from bob", "Add reaction");
    try app.click("👍");
    try app.click("👍 1");
    try app.act("from bob", "Reply");
    app.enter("answer");
    try app.open(secret);
    try app.waitRequests("/redact/", 1);
    try app.open(plain);
    try std.testing.expect(app.tester.hasText("answer"));
    try std.testing.expect(!app.tester.hasText("👍 1"));
}

test "a room that was open before shows its messages in the first frame" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.open(secret);
    try app.waitGone("from bob");
    app.state.workspace.pending_select = try gpa.dupe(u8, plain);
    app.tester.ctx.changed = true;
    app.tester.settle(0);
    try std.testing.expect(app.tester.hasText("from bob"));
}

test "delete asks first, and a deleted message has no actions" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("mine");
    app.frame();
    try app.click("Send");
    _ = try app.sent(2);
    try app.synced("mine");

    try app.act("mine", "Delete");
    try std.testing.expect(app.tester.hasText("Delete this message?"));
    try app.click("Keep");
    try std.testing.expectEqual(0, app.hub.count("/redact/"));

    try app.act("mine", "Delete");
    try app.click("Delete message");
    try std.testing.expect(app.tester.hasText("Message deleted"));
    try app.waitRequests("/redact/%24event1/", 1);
    try std.testing.expectError(error.MissingActions, app.trigger("Message deleted"));
}

test "a deleted target and a room change leave the composer mode, and sign-out purges it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("room draft");
    try app.act("from bob", "Reply");
    try app.open(secret);
    try std.testing.expect(!app.tester.hasText("Replying to " ++ bob));
    try app.open(plain);
    try app.waitText("from bob");
    try std.testing.expect(!app.tester.hasText("Replying to " ++ bob));
    try std.testing.expectEqualStrings("room draft", app.draft(plain).text());

    try app.act("from bob", "Reply");
    try app.waitText("Replying to " ++ bob);
    try app.receiveEvent(plain, "B/2",
        \\{"type":"m.room.redaction","sender":"@bob:matrix.test","event_id":"$gone","origin_server_ts":2,"redacts":"$event0","content":{"redacts":"$event0"}}
    );
    try app.waitText("The message was deleted.");
    try std.testing.expect(!app.tester.hasText("Replying to " ++ bob));
    try std.testing.expectEqualStrings("room draft", app.draft(plain).text());

    try desktop.clickSignOut(&app.tester);
    try desktop.settleRequest(&app.state, &app.tester);
    const after = &app.state.workspace.message_actions;
    try std.testing.expect(after.mode == .none and after.ops.items.len == 0);
    try std.testing.expectEqualStrings("", after.edit_buffer.text());
}

test "a thread starts from a message, and the panel composer writes into it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.draft(plain).set("room draft");
    try app.act("from bob", "Create thread");
    try app.waitText("No replies yet");
    app.enter("first");
    const first = try app.sent(2);
    try App.expectContains(first, "\"rel_type\":\"m.thread\",\"event_id\":\"$event0\",\"is_falling_back\":true,\"m.in_reply_to\":{\"event_id\":\"$event0\"}");
    try app.synced("first");
    try app.waitText("1 reply");
    app.enter("second");
    // The first text was cleared, so nothing is left of it in the second.
    const second = try app.sent(3);
    try App.expectContains(second, "\"body\":\"second\"");
    try App.expectContains(second, "\"is_falling_back\":true,\"m.in_reply_to\":{\"event_id\":\"$event1\"}");
    try app.waitText("2 replies");

    // A genuine reply inside the thread.
    try app.act("first", "Reply");
    app.enter("third");
    try App.expectContains(try app.sent(4), "\"is_falling_back\":false,\"m.in_reply_to\":{\"event_id\":\"$event1\"}");
    try app.waitText("third");
    try std.testing.expectEqualStrings("room draft", app.draft(plain).text());
}

test "with the thread panel open, Escape closes only the suggestions of the room composer" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.act("from bob", "Create thread");
    try app.waitText("No replies yet");
    const workspace = &app.state.workspace;
    app.draft(plain).focus();
    app.frame();
    app.tester.typeText("@bo");
    app.frame();
    try std.testing.expect(workspace.message_actions.mentions.open);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(!workspace.message_actions.mentions.open and workspace.side_panel_open);
}

test "a narrow window writes in threads from the room composer" {
    var app: App = undefined;
    try app.start(600);
    defer app.deinit();
    try app.act("from bob", "Create thread");
    try std.testing.expect(app.tester.hasText("Replying in thread"));
    app.enter("narrow");
    try App.expectContains(try app.sent(2), "\"rel_type\":\"m.thread\",\"event_id\":\"$event0\"");
}

test "the pointer over a message shows its actions without moving anything" {
    for ([_]f32{ 1160, 600 }) |width| {
        var app: App = undefined;
        try app.start(width);
        defer app.deinit();
        try std.testing.expect(app.tool("Reply to message") == null);
        const before = app.tester.findText("from bob").?;
        try app.useTool("from bob", "Reply to message");
        try std.testing.expect(app.tester.hasText("Replying to " ++ bob));
        // Another user's message.
        try std.testing.expect(app.tool("Edit message") == null);
        try std.testing.expectEqual(before.x, app.tester.findText("from bob").?.x);
        try app.useTool("from bob", "Add reaction");
        try app.click("👍");
        try std.testing.expect(app.tester.hasText("👍 1"));
        app.tester.moveTo(1, 1);
        app.frame();
        try std.testing.expect(app.tool("Reply to message") == null);
        const rect = app.tester.findText("from bob").?;
        app.tester.secondaryClick(rect.x + 2, rect.y + 2);
        app.frame();
        try std.testing.expect(app.tester.hasText("Create thread"));
    }
}

var opened: ?[]u8 = null;

test "a message shows its Markdown, and its links open in the browser" {
    MessageText.open_url = struct {
        fn open(url: Text) bool {
            if (opened) |old| gpa.free(old);
            opened = gpa.dupe(u8, url) catch null;
            return true;
        }
    }.open;
    defer if (opened) |url| gpa.free(url);
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"**Read** [the docs](https://docs.example/a) or https://b.example/c.\\n> quoted\"}");
    try app.waitText("Read the docs or https://b.example/c.");
    try std.testing.expect(app.tester.hasText("quoted"));
    app.frame();
    for ([_][2]Text{ .{ "the docs, https://docs.example/a", "https://docs.example/a" }, .{ "https://b.example/c", "https://b.example/c" } }) |link| {
        const label, const url = link;
        const rect = app.tool(label) orelse return error.MissingLink;
        const text = app.tester.findText("Read the docs or https://b.example/c.").?;
        try std.testing.expect(rect.x > text.x and rect.w > 20 and rect.x + rect.w <= text.x + text.w);
        app.tester.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        try std.testing.expectEqualStrings(url, opened.?);
    }
}

test "Tab reaches a wrapped link once, shows where it is, and Enter opens it" {
    MessageText.open_url = struct {
        fn open(url: Text) bool {
            if (opened) |old| gpa.free(old);
            opened = gpa.dupe(u8, url) catch null;
            return true;
        }
    }.open;
    opened = null;
    defer if (opened) |url| {
        gpa.free(url);
        opened = null;
    };
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const words = "many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words " ++ "with many words";
    const url = "https://docs.example/long";
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"go to [" ++ words ++ "](" ++ url ++ ") now\"}");
    const t = &app.tester;
    const text = "go to " ++ words ++ " now";
    try app.waitText(text);
    var visits: usize = 0;
    var first: ?u64 = null;
    for (0..120) |_| {
        t.key(.tab);
        app.frame();
        if (first == t.ctx.focus) break;
        if (first == null) first = t.ctx.focus;
        const item = for (t.ctx.a11y_items.items) |item| {
            if (item.id == t.ctx.focus) break item;
        } else continue;
        if (item.role != .link or !std.mem.endsWith(u8, item.label, url)) continue;
        visits += 1;
        const rect = t.ctx.rects.get(item.id).?;
        const line = t.findText(text).?;
        try std.testing.expect(rect.h > 30 and rect.y == line.y);
        const node = for (t.ctx.nodes.items) |node| {
            if (node.id == item.id) break node;
        } else return error.MissingLink;
        try std.testing.expectEqual(t.ctx.theme.text, node.style.border orelse return error.NoFocusRing);
        t.key(.enter);
        app.frame();
        try std.testing.expectEqualStrings(url, opened orelse return error.NotOpened);
    } else return error.TabNeverComesRound;
    try std.testing.expectEqual(1, visits);
}

test "a code block shows without its fence and has the colours of its language" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"```zig\\nreturn 12; // done\\n```\"}");
    try app.waitText("return 12; // done");
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, "return 12; // done")) continue;
        const spans = node.content.text.spans;
        try std.testing.expectEqual(3, spans.len);
        for (spans, [_][2]u32{ .{ 0, 6 }, .{ 7, 9 }, .{ 11, 18 } }) |span, range| {
            try std.testing.expectEqual(range, .{ span.start, span.end });
            try std.testing.expect(span.color != null);
        }
        break;
    } else return error.MissingCode;
}

test "forwarding asks for a room, sends the text there and Escape forgets it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const secrets = app.shown(secret);
    try app.useTool("from bob", "Forward message");
    try std.testing.expect(app.tester.hasText("Forward to a room…"));
    // An encrypted room is offered only when it can be written to.
    if (!Inbox.Crypto.enabled) try std.testing.expectEqual(secrets, app.shown(secret));
    // No room was named, so Enter sends nothing.
    app.tester.key(.enter);
    app.frame();
    try std.testing.expect(app.state.workspace.message_actions.forward != null);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try std.testing.expect(app.state.workspace.message_actions.forward == null);

    try app.act("from bob", "Forward");
    app.enter("other");
    try std.testing.expect(app.tester.hasText("Forwarded to " ++ other));
    try std.testing.expectEqual(1, app.shown("from bob"));
    try App.expectContains(try app.sent(2), "\"body\":\"from bob\"");
    try std.testing.expectEqualStrings(other, app.hub.events.items[1].room);
    try std.testing.expect(app.state.workspace.message_actions.forward == null);
}

test "a message is forwarded from the thread panel, by the bar and by the menu" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.act("from bob", "Create thread");
    app.enter("in thread");
    _ = try app.sent(2);
    // The room shows the last answer of a thread, so this one is only in the panel.
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"later\",\"m.relates_to\":{\"rel_type\":\"m.thread\",\"event_id\":\"$event0\"}}");
    try app.waitText("2 replies");
    try app.synced("in thread");
    try app.useTool("in thread", "Forward message");
    app.enter("other");
    try App.expectContains(try app.sent(4), "\"body\":\"in thread\"");
    try app.act("in thread", "Forward");
    app.enter("other");
    try App.expectContains(try app.sent(5), "\"body\":\"in thread\"");
    try std.testing.expectEqualStrings(other, app.hub.events.items[4].room);
}

test "the actions of a message whose top is scrolled out stay in view, and close its menu" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const lines: [80 * 6]u8 = comptime @bitCast(@as([80][6]u8, @splat("line\\n".*)));
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"" ++ lines ++ "end\"}");
    try app.waitText(bob);
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.reader.messages.items.len == 2) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    app.frame();
    app.tester.moveTo(600, 400);
    app.frame();
    const more = app.tool("More actions") orelse return error.MissingTool;
    try std.testing.expect(more.y > 48);
    app.tester.click(more.x + 16, more.y + 16);
    app.frame();
    try std.testing.expect(app.state.workspace.message_actions.menu != null);
    app.tester.moveTo(600, 400);
    app.frame();
    // The menu covers what is behind it: a click there only closes it.
    app.tester.click(600, 400);
    app.frame();
    try std.testing.expect(app.state.workspace.message_actions.menu == null);
    app.tester.moveTo(600, 400);
    app.frame();
    const reply = app.tool("Reply to message") orelse return error.MissingTool;
    app.tester.click(reply.x + 16, reply.y + 16);
    app.frame();
    try std.testing.expect(app.tester.hasText("Replying to " ++ bob));
}

test "the actions do not stay behind for a message that is scrolled away" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    for (0..40) |i| {
        var buf: [64]u8 = undefined;
        try app.hub.receiveMessage(plain, bob, try std.fmt.bufPrint(&buf, "{{\"msgtype\":\"m.text\",\"body\":\"line {d}\"}}", .{i}));
    }
    try app.waitText("line 39");
    for (0..5) |_| app.tester.scroll(600, 300, 40);
    app.frame();
    const first = for (app.tester.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.startsWith(u8, node.content.text.str, "line ") and node.rect.y > 70) break node.rect;
    } else return error.Missing;
    app.tester.moveTo(600, first.y + first.h / 2);
    app.frame();
    const more = app.tool("More actions") orelse return error.MissingTool;
    const id = app.state.workspace.room_states.getPtr(plain).?.scroll_id;
    const start = ui.scrollOffset(&app.tester.ctx, id, .y);
    // Like a touchpad, so the pointer never leaves the actions.
    for (0..30) |_| app.tester.scroll(more.x + 16, more.y + 4, -6);
    app.frame();
    try std.testing.expect(ui.scrollOffset(&app.tester.ctx, id, .y) > start + 100);
    // Off the gap between two rows.
    app.tester.moveTo(more.x + 16, more.y + 10);
    app.frame();
    const reply = app.tool("Reply to message") orelse return error.MissingTool;
    app.tester.click(reply.x + 16, reply.y + 16);
    app.frame();
    // In the timeline and as the quote of the composer.
    const target = app.tester.findText(app.state.workspace.message_actions.mode.reply.preview).?;
    try std.testing.expect(target.y + target.h > 48 and target.y < 500);
}

test "Enter can start a new line, and the chat settings change the messages" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const chat = &app.state.workspace.customization.chat;
    app.state.workspace.settings.is_open = true;
    app.frame();
    try app.click("Chat");
    try app.click("Enter sends the message");
    try std.testing.expect(!chat.enter_sends);
    try app.click("Show avatars");
    try app.click("Show actions under the pointer");
    try app.click("Close");

    app.draft(plain).focus();
    app.frame();
    app.enter("**one**");
    app.enter("two");
    try std.testing.expectEqualStrings("**one**\ntwo\n", app.draft(plain).text());
    app.tester.ctx.input.ctrl = true;
    app.tester.key(.enter);
    app.tester.ctx.input.ctrl = false;
    app.frame();
    try App.expectContains(try app.sent(2), "\"body\":\"**one**\\ntwo");
    try std.testing.expect(!app.tester.hasText("**one**\ntwo\n"));
    chat.markdown = false;
    app.frame();
    try std.testing.expect(app.tester.hasText("**one**\ntwo\n") or app.tester.hasText("**one**\ntwo"));

    // Neither avatars nor the buttons under the pointer.
    try std.testing.expect(!app.tester.hasText("b"));
    try app.tester.hoverText("from bob");
    app.frame();
    try std.testing.expect(app.tool("Reply to message") == null);
}

test "the keyboard mentions members, walks the rooms and writes without a click" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    // The first letter lands in the composer.
    app.tester.ctx.focus = 0;
    app.frame();
    app.tester.typeText("h");
    app.tester.typeText("i @bo");
    app.frame();
    const draft = &workspace.drafts.getPtr(plain).?.buffer;
    try std.testing.expectEqualStrings("hi @bo", draft.text());
    try std.testing.expect(workspace.message_actions.mentions.open and app.tester.hasText(bob));
    // Escape closes the suggestions, another letter opens them again.
    try std.testing.expect(app.tester.shortcut(.{ .key = ui.Shortcut.escape }));
    app.frame();
    try std.testing.expect(!workspace.message_actions.mentions.open);
    app.tester.typeText("b");
    app.frame();
    try std.testing.expect(workspace.message_actions.mentions.open);
    app.tester.key(.enter);
    app.frame();
    try std.testing.expectEqualStrings("hi " ++ bob ++ " ", draft.text());
    // Without suggestions, Escape and Enter do what they always did.
    try std.testing.expect(!workspace.message_actions.mentions.escape());
    app.tester.typeText("ok");
    app.frame();
    try std.testing.expectEqualStrings("hi " ++ bob ++ " ok", draft.text());

    // Also inside a word, by a click.
    draft.set("@bobby!");
    draft.want_caret = 3;
    app.frame();
    app.frame();
    try std.testing.expect(workspace.message_actions.mentions.open);
    const box = app.tester.ctx.rects.get(draft.last_id).?;
    app.tester.click(box.x + 40, box.y - 8 - 20);
    app.frame();
    try std.testing.expectEqualStrings(bob ++ " !", draft.text());
    const first = try gpa.dupe(u8, workspace.selected.?);
    defer gpa.free(first);
    try std.testing.expect(app.tester.shortcut(.{ .key = ui.Shortcut.down, .alt = true }));
    app.frame();
    try std.testing.expect(!std.mem.eql(u8, first, workspace.selected.?));
    try std.testing.expect(app.tester.shortcut(.{ .key = ui.Shortcut.up, .alt = true }));
    app.frame();
    try std.testing.expectEqualStrings(first, workspace.selected.?);

    // The arrows choose in the quick switcher.
    const second = try gpa.dupe(u8, workspace.worker.rooms.items[1].id);
    defer gpa.free(second);
    try std.testing.expect(app.tester.shortcut(.{ .key = 'k', .cmd = true }));
    app.frame();
    app.tester.key(.down);
    app.tester.key(.down);
    app.tester.key(.up);
    app.tester.key(.enter);
    app.frame();
    try std.testing.expect(!workspace.quick_switcher_open);
    try std.testing.expectEqualStrings(second, workspace.selected.?);
    // What the arrows chose is forgotten, so a message is not forwarded there unasked.
    try app.open(plain);
    try app.waitText("from bob");
    _ = app.tester.shortcut(.{ .key = 'k', .cmd = true });
    app.tester.key(.down);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    try app.useTool("from bob", "Forward message");
    app.tester.key(.enter);
    app.frame();
    try std.testing.expect(workspace.message_actions.forward != null);
}

test "actions are reachable by keyboard focus" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    _ = try app.trigger("from bob");
    try std.testing.expect(!app.tester.hasText("···"));
    for (0..80) |_| {
        app.tester.key(.tab);
        app.frame();
        const items = app.tester.ctx.a11y_items.items;
        if (for (items) |item| {
            if (item.id == app.tester.ctx.focus) break std.mem.eql(u8, item.label, "Message actions");
        } else false) break;
    } else return error.NotFocusable;
    try std.testing.expect(app.tester.hasText("···"));
    app.tester.key(.enter);
    app.frame();
    try std.testing.expect(app.tester.hasText("Create thread"));
}

test "an encrypted room without encryption offers no reply, but can delete" {
    if (Inbox.Crypto.enabled) return;
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.receiveEvent(secret, "A/9",
        \\{"type":"m.room.encrypted","sender":"@alice:matrix.test","event_id":"$sealed","origin_server_ts":2,"content":{}}
    );
    try app.open(secret);
    try app.waitText("Encrypted message");
    try app.actions("Encrypted message");
    try std.testing.expect(!app.tester.hasText("Reply") and !app.tester.hasText("Add reaction"));
    try app.click("Delete");
    try app.click("Delete message");
    try app.waitText("Message deleted");
}

test "a short room loads the history before its first sync by itself until it is complete" {
    // With a limit of zero, the room opens without any message.
    for ([_]usize{ 1, 0 }) |limit| {
        var app: App = undefined;
        try app.startLimited(1200, limit, .{});
        defer app.deinit();
        for ([_]Text{ "oldest", "older", "old", "from bob" }) |body| try app.waitText(body);
        try app.waitGone("Load earlier messages");
        try std.testing.expectEqual(2, app.hub.count("/messages?"));
    }
}

test "history that the server refuses is not asked for again until the user does" {
    var app: App = undefined;
    try app.startLimited(1200, 1, .{ .status = "403 Forbidden" });
    defer app.deinit();
    try app.waitRequests("/messages?", 1);
    try app.waitText("Load earlier messages");
    for (0..40) |_| {
        app.tester.settle(0.05);
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try std.testing.expectEqual(1, app.hub.count("/messages?"));
    try app.click("Load earlier messages");
    try app.waitText("oldest");
    try app.waitGone("Load earlier messages");
}

test "a server that is busy gets no request for history before the time it named" {
    var app: App = undefined;
    try app.startLimited(1200, 1, .{ .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"synthetic\",\"retry_after_ms\":60000}" });
    defer app.deinit();
    try app.waitRequests("/messages?", 1);
    // Syncs go on meanwhile.
    for ([_]Text{ "first", "second", "third" }) |body| {
        try app.hub.receiveMessage(plain, bob, app.tester.ctx.print("{{\"msgtype\":\"m.text\",\"body\":\"{s}\"}}", .{body}));
        try app.waitText(body);
    }
    try std.testing.expectEqual(1, app.hub.count("/messages?"));
    try app.click("Load earlier messages");
    try app.waitText("oldest");
}

test "a room whose history shows nothing does not load all of it at once" {
    var app: App = undefined;
    try app.startLimited(1200, 1, .{ .unseen = 60 });
    defer app.deinit();
    try app.waitText("Load earlier messages");
    const workspace = &app.state.workspace;
    for (0..4000) |_| {
        app.tester.settle(0.05);
        // It gave up, and nothing runs.
        if (!workspace.room_states.getPtr(plain).?.more_history and workspace.backfill_action_id == null and
            workspace.reader.job == null and !workspace.reader.dirty) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.StillLoading;
    const before = app.hub.count("/messages?");
    // Each answer has two events.
    try std.testing.expect(before >= 3 and before <= 8);
    // The user can go on.
    try app.click("Load earlier messages");
    try app.waitRequests("/messages?", before + 1);
}

/// Where the character at `at` of a message begins. In the thread panel, if asked for.
fn charAt(app: *App, body: Text, size: f32, at: usize, in_panel: bool) !ui.Point {
    var found: ?ui.Point = null;
    for (app.tester.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, body)) continue;
        if ((node.rect.x > 780) != in_panel) continue;
        // Below the header of the panel, which says the same.
        found = .{ .x = node.rect.x + app.tester.ctx.text.caretX(body, .{ .size = size }, at), .y = node.rect.y + 6 };
    }
    return found orelse error.MissingMessage;
}

test "message text is selected by a drag or a double-click and copied, in the room and in a thread" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const body = "alpine parrot habitat";
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"" ++ body ++ "\"}");
    try app.synced(body);
    const t = &app.tester;
    const copy: ui.Shortcut = .{ .key = 'c', .cmd = true };
    const word = "alpine ".len;

    for ([_]bool{ false, true }) |in_panel| {
        if (in_panel) {
            try app.act(body, "Create thread");
            try app.waitText("No replies yet");
        }
        const size: f32 = if (in_panel) 12 else 14;
        const from = try charAt(&app, body, size, word, in_panel);
        const to = try charAt(&app, body, size, word + "parrot".len, in_panel);
        // The press takes the focus from the composer, where only shortcuts arrive.
        app.draft(plain).focus();
        app.frame();
        t.doubleClick(from.x + 8, from.y);
        try std.testing.expectEqualStrings("parrot", t.ctx.selection.text.items);
        try std.testing.expect(t.shortcut(copy));
        try std.testing.expectEqualStrings("parrot", t.clipboard.items);
        // With the focus back in the composer, Copy is an operation of its field.
        t.clipboard.clearRetainingCapacity();
        app.draft(plain).focus();
        app.frame();
        t.textOps(&.{.{ .command = .copy }});
        try std.testing.expectEqualStrings("parrot", t.clipboard.items);

        t.drag(from.x, from.y, to.x + 1, to.y);
        try std.testing.expectEqualStrings("parrot", t.ctx.selection.text.items);
        t.drag(from.x, from.y, from.x + 400, from.y);
        try std.testing.expect(t.shortcut(copy));
        try std.testing.expectEqualStrings("parrot habitat", t.clipboard.items);
        t.click(from.x, from.y);
        try std.testing.expectEqual(0, t.ctx.selection.text.items.len);
        // Without a selection, the combination is not taken.
        try std.testing.expect(!t.shortcut(copy));
    }
}

test "controls over and beside a message neither select nor lose their clicks" {
    MessageText.open_url = struct {
        fn open(url: Text) bool {
            if (opened) |old| gpa.free(old);
            opened = gpa.dupe(u8, url) catch null;
            return true;
        }
    }.open;
    opened = null;
    defer if (opened) |url| {
        gpa.free(url);
        opened = null;
    };
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    try app.act("from bob", "Reply");
    app.enter("see https://b.example/c now");
    _ = try app.sent(2);
    try app.settled();
    app.frame();

    // The quote above the text, and the name of its sender.
    for ([_]Text{ "from bob", bob }) |label| {
        const quote = for (0..t.ctx.nodes.items.len) |i| {
            const node = t.ctx.nodes.items[t.ctx.nodes.items.len - 1 - i];
            if (node.content == .text and std.mem.eql(u8, node.content.text.str, label)) break node.rect;
        } else return error.MissingQuote;
        t.drag(quote.x + 2, quote.y + 5, quote.x + quote.w, quote.y + 5);
        try std.testing.expectEqual(0, t.ctx.selection.text.items.len);
    }
    const link = app.tool("https://b.example/c") orelse return error.MissingLink;
    t.click(link.x + 10, link.y + 5);
    try std.testing.expectEqualStrings("https://b.example/c", opened.?);
    try std.testing.expectEqual(0, t.ctx.selection.text.items.len);

    // A selection stays when its message gets the menu, whose buttons work.
    const at = try charAt(&app, "see https://b.example/c now", 14, 0, false);
    t.doubleClick(at.x + 6, at.y);
    try std.testing.expectEqualStrings("see", t.ctx.selection.text.items);
    t.secondaryClick(at.x + 6, at.y);
    app.frame();
    try std.testing.expect(t.hasText("Create thread"));
    try std.testing.expectEqualStrings("see", t.ctx.selection.text.items);
    try app.click("Add reaction");
    try app.click("👍");
    try app.waitText("👍 1");
    const pill = t.findText("👍 1").?;
    t.drag(pill.x + 1, pill.y + 5, pill.x + pill.w, pill.y + 5);
    try std.testing.expectEqual(0, t.ctx.selection.text.items.len);
    try app.useTool("see https://b.example/c now", "Reply to message");
    try std.testing.expect(t.hasText("Replying to " ++ alice));
}

test "a selection ends with its room and with the session" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const s = &app.tester.ctx.selection;
    for ([_]bool{ false, true }) |sign_out| {
        const at = try charAt(&app, "from bob", 14, 0, false);
        app.tester.doubleClick(at.x + 6, at.y);
        try std.testing.expectEqualStrings("from", s.text.items);
        const memory = s.text.allocatedSlice();
        const used = s.text.items.len;
        if (sign_out) {
            try desktop.clickSignOut(&app.tester);
            try desktop.settleRequest(&app.state, &app.tester);
        } else try app.open(other);
        try std.testing.expect(s.anchor == null and s.focus == null and s.text.items.len == 0);
        // Zeros come from the wipe only: a list that is cleared in Debug gets another pattern.
        try std.testing.expect(std.mem.allEqual(u8, memory[0..used], 0));
        // The rest was never written: it has the pattern of new memory, or was wiped too.
        for (memory[used..]) |byte| try std.testing.expect(byte == 0 or byte == 0xaa);
        if (sign_out) break;
        try app.open(plain);
        try app.waitText("from bob");
        try std.testing.expectEqual(0, s.text.items.len);
    }
}

test "the composer grows with its lines up to a limit, and each setting has its key for a new line" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const draft = app.draft(plain);
    draft.focus();
    app.frame();
    const line = t.ctx.rects.get(draft.last_id).?.h;
    // The space around the only line belongs to the field too.
    const box = t.ctx.rects.get(draft.last_id).?;
    t.ctx.focus = 0;
    t.click(box.x + 50, box.y - 3);
    app.frame();
    try std.testing.expectEqual(draft.last_id, t.ctx.focus);
    t.typeText("one");
    t.setMods(.{ .shift = true });
    t.key(.enter);
    t.setMods(.{});
    t.typeText("two");
    app.frame();
    try std.testing.expectEqualStrings("one\ntwo", draft.text());
    try std.testing.expectApproxEqAbs(line * 2, t.ctx.rects.get(draft.last_id).?.h, 1);
    t.key(.enter);
    app.frame();
    try std.testing.expectEqualStrings("", draft.text());
    try App.expectContains(try app.sent(2), "\"body\":\"one\\ntwo\"");
    try std.testing.expectApproxEqAbs(line, t.ctx.rects.get(draft.last_id).?.h, 1);

    app.state.workspace.customization.chat.enter_sends = false;
    for (0..20) |_| t.key(.enter);
    app.frame();
    try std.testing.expectEqual(20, draft.text().len);
    try std.testing.expectApproxEqAbs(line * 8, t.ctx.rects.get(draft.last_id).?.h, 1);
    draft.set("");
    app.frame();
    app.enter("three");
    try std.testing.expectEqualStrings("three\n", draft.text());
    // Systems offer it as a shortcut before it is a key.
    try std.testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter, .cmd = true }));
    app.frame();
    try std.testing.expectEqualStrings("", draft.text());
    try App.expectContains(try app.sent(3), "\"body\":\"three");
    // Only the composer that has the focus sends.
    draft.set("four");
    t.ctx.focus = 0;
    app.frame();
    try std.testing.expect(!t.shortcut(.{ .key = ui.Shortcut.enter, .cmd = true }));
    try std.testing.expectEqualStrings("four", draft.text());
}

test "text of several lines completes a mention, survives an edit and leaves no history at sign-out" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const t = &app.tester;
    const chat = &app.state.workspace.customization.chat;
    const mentions = &app.state.workspace.message_actions.mentions;
    const draft = app.draft(plain);
    draft.focus();
    app.frame();
    for ([_]bool{ true, false }, [_]std.meta.Child(@FieldType(@FieldType(ui.Context, "input"), "key")){ .enter, .tab }) |enter_sends, choose| {
        chat.enter_sends = enter_sends;
        draft.set("above\n\nbelow");
        draft.want_caret = "above\n".len;
        app.frame();
        t.typeText("@bo");
        app.frame();
        try std.testing.expect(mentions.open);
        // The arrows choose in the list and leave the caret where it is.
        t.key(.down);
        t.key(.up);
        t.key(choose);
        app.frame();
        try std.testing.expectEqualStrings("above\n" ++ bob ++ " \nbelow", draft.text());
        t.typeText("!");
        app.frame();
        try std.testing.expectEqualStrings("above\n" ++ bob ++ " !\nbelow", draft.text());
    }
    chat.enter_sends = true;
    draft.set("mine");
    app.frame();
    try app.click("Send");
    try app.synced("mine");
    draft.set("kept\ndraft");
    app.frame();
    try app.act("mine", "Edit");
    t.setMods(.{ .shift = true });
    t.key(.enter);
    t.setMods(.{});
    app.enter("too");
    try App.expectContains(try app.sent(3), "\"body\":\"* mine\\ntoo\"");
    try std.testing.expectEqualStrings("kept\ndraft", draft.text());
    try app.open(other);
    try app.open(plain);
    try std.testing.expectEqualStrings("kept\ndraft", app.draft(plain).text());

    app.draft(plain).focus();
    app.frame();
    t.typeText("?");
    app.frame();
    const id = app.draft(plain).last_id;
    var snaps: usize = 0;
    for (t.ctx.edits.getPtr(id).?.undo.snaps) |snap| snaps += snap.bytes.len;
    try std.testing.expect(snaps > 0);
    try desktop.clickSignOut(t);
    try desktop.settleRequest(&app.state, t);
    try std.testing.expect(t.ctx.edits.get(id) == null);
    var edits = t.ctx.edits.valueIterator();
    while (edits.next()) |edit| for (edit.undo.snaps) |snap| {
        try std.testing.expect(std.mem.find(u8, snap.bytes, "mine") == null and std.mem.find(u8, snap.bytes, "draft") == null);
    };
}

/// Not a file of the app, whose name a paste brings.
fn sampleFile(app: *App, name: Text, bytes: Text) ![]u8 {
    try app.tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    return std.fs.path.join(gpa, &.{ app.root, name });
}

fn samplePng(width: usize, height: usize) ![]u8 {
    const pixels = try gpa.alloc(u8, width * height * 4);
    defer gpa.free(pixels);
    for (pixels, 0..) |*byte, i| byte.* = if (i % 4 == 3) 255 else @truncate(i *% 7919 >> 3);
    return ui.png.encode(gpa, .{ .bytes = pixels, .width = @intCast(width), .height = @intCast(height) });
}

test "a pasted picture is attached from memory, sent with its size and never in a file" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    app.state.workspace.customization.chat.auto_pictures = false;
    const t = &app.tester;
    const png = try samplePng(30, 20);
    defer gpa.free(png);
    app.draft(plain).focus();
    app.frame();
    t.clipboard_image = png;
    t.paste();
    app.frame();
    const staged = &(app.state.workspace.staged_attachment orelse return error.NotAttached);
    try std.testing.expectEqualStrings(png, staged.bytes.?);
    try std.testing.expect(staged.width == 30 and staged.height == 20);
    try std.testing.expect(t.hasText("image.png"));
    try std.testing.expect(t.clipboard.items.len == 0 and app.draft(plain).text().len == 0);
    try std.testing.expect(!try @import("client/tests.zig").dirContains(app.tmp.dir, png[png.len - 40 ..]));

    try app.click("Send");
    try App.expectContains(try app.sent(2), "\"w\":30");
    try App.expectContains(try app.sent(2), "\"body\":\"image.png\"");
    try std.testing.expectEqualStrings(png, app.hub.media.items[0].bytes);
    try std.testing.expect(app.state.workspace.staged_attachment == null);
    try std.testing.expect(!try @import("client/tests.zig").dirContains(app.tmp.dir, png[png.len - 40 ..]));
}

test "a pasted picture over the limit is refused before it is converted" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    const t = &app.tester;
    const limit = @import("client/Media.zig").max_fetch_bytes;
    const png = try samplePng(30, 20);
    defer gpa.free(png);
    const large = try gpa.alloc(u8, limit + 1);
    defer gpa.free(large);
    @memset(large, 0);
    @memcpy(large[0..png.len], png);
    app.draft(plain).focus();
    app.frame();

    // NanoUI gives nothing at all, as for an empty clipboard, so one notice covers both.
    t.clipboard_image = large;
    t.paste();
    app.frame();
    try std.testing.expect(workspace.staged_attachment == null);
    try std.testing.expect(t.hasText("Nothing to paste, or the picture is over 50 MiB."));
    try std.testing.expect(try t.ctx.clipboard.readImage(gpa) == null);

    t.clipboard_image = large[0..limit];
    t.paste();
    app.frame();
    try std.testing.expectEqual(limit, workspace.staged_attachment.?.bytes.?.len);
    try std.testing.expect(workspace.staged_notice == null);
}

test "a paste attaches the first file, a picture that is none is refused, and text stays text" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    const t = &app.tester;
    const png = try samplePng(12, 34);
    defer gpa.free(png);
    const path = try sampleFile(&app, "pasted.png", png);
    defer gpa.free(path);
    app.draft(plain).focus();
    app.frame();

    t.clipboard_image = "no picture at all, whatever it says";
    t.paste();
    app.frame();
    try std.testing.expect(workspace.staged_attachment == null);
    try std.testing.expect(t.hasText("The pasted picture could not be read."));

    // Files come before the picture of them.
    t.clipboard_files = &.{ path, "/nowhere" };
    t.paste();
    app.frame();
    try std.testing.expect(t.hasText("pasted.png"));
    try std.testing.expect(t.hasText("Only one file can be attached at a time. This is the first."));
    try std.testing.expect(workspace.staged_attachment.?.bytes == null);
    for (0..4000) |_| {
        app.frame();
        if (workspace.staged_attachment.?.width != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(workspace.staged_attachment.?.width == 12 and workspace.staged_attachment.?.height == 34);

    try t.clipboard.appendSlice(std.testing.allocator, "only words");
    t.paste();
    app.frame();
    try std.testing.expectEqualStrings("only words", app.draft(plain).text());
    try std.testing.expectEqualStrings("pasted.png", workspace.staged_attachment.?.filename);
}

test "the file of an attachment is not read by the view, and a folder is no file" {
    var workspace: @import("Workspace.zig") = .{};
    defer workspace.deinit(io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = try samplePng(8, 8);
    defer gpa.free(png);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = png });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const path = try std.fs.path.join(gpa, &.{ root, "a.png" });
    defer gpa.free(path);
    try std.testing.expect(workspace.stageAttachment(io, path));
    // It is taken over in a later frame.
    try std.testing.expect(workspace.staged_attachment.?.loading != null and workspace.staged_attachment.?.picture == null);
    try std.testing.expect(!workspace.stageAttachment(io, root));
}

test "a picture that is sent as a document is a file with its bytes, and nothing shows it" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const ws = &app.state.workspace;
    // A PNG only by its name and its first bytes.
    const bytes = "\x89PNG\r\n\x1a\nnot really";
    try app.tmp.dir.writeFile(io, .{ .sub_path = "scan.png", .data = bytes });
    const path = try app.tmp.dir.realPathFileAlloc(io, "scan.png", gpa);
    defer gpa.free(path);
    try std.testing.expect(ws.stageAs(io, path, .document));
    try std.testing.expect(ws.staged_attachment.?.loading == null and ws.staged_attachment.?.preview() == null);
    app.draft(plain).focus();
    app.frame();
    app.tester.key(.enter);
    app.frame();
    const sent = try app.sent(2);
    try App.expectContains(sent, "\"msgtype\":\"m.file\"");
    try App.expectContains(sent, "\"mimetype\":\"image/png\"");
    try std.testing.expect(std.mem.find(u8, sent, "\"w\":") == null and std.mem.find(u8, sent, "thumbnail") == null);
    // By its type, it is a picture.
    try std.testing.expect(ws.stageAttachment(io, path));
    try std.testing.expectEqual(.image, ws.staged_attachment.?.msgtype);
}

const waiting_picture = "Sending when the picture is ready";

/// Attaches the picture and holds it in the state of one on a slow disk, until the flag is true.
fn stageSlow(app: *App, path: Text) !*std.atomic.Value(bool) {
    const workspace = &app.state.workspace;
    try std.testing.expect(workspace.stageAttachment(io, path));
    const done = &workspace.staged_attachment.?.loading.?.done;
    for (0..4000) |_| {
        if (done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    done.store(false, .release);
    app.frame();
    return done;
}

fn write(app: *App, text: Text) void {
    app.draft(plain).set(text);
    app.frame();
}

/// Time for anything that is sent by mistake.
fn linger(app: *App) !void {
    for (0..20) |_| {
        app.frame();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
}

test "a picture that still loads is sent once it has, with its size, and only once" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    workspace.customization.chat.auto_pictures = false;
    const png = try samplePng(12, 34);
    defer gpa.free(png);
    const path = try sampleFile(&app, "slow.png", png);
    defer gpa.free(path);
    for ([_]enum { room, session, sent }{ .room, .sent, .session }) |way| {
        const done = try stageSlow(&app, path);
        write(&app, "a caption");
        try app.click("Send");
        try std.testing.expect(app.tester.hasText(waiting_picture) and app.tool("Remove") == null);
        try app.click("Send");
        try std.testing.expect(workspace.staged_attachment != null);
        try std.testing.expectEqualStrings("", app.draft(plain).text());
        const before = app.hub.count("/media/v3/upload");
        switch (way) {
            .room => try app.open(other),
            .session => {
                try desktop.clickSignOut(&app.tester);
                try desktop.settleRequest(&app.state, &app.tester);
            },
            .sent => {
                // Also behind another page.
                workspace.main_view = .notifications;
                app.frame();
                done.store(true, .release);
                const content = try app.sent(2);
                try App.expectContains(content, "\"w\":12");
                try App.expectContains(content, "\"h\":34");
                try App.expectContains(content, "\"body\":\"a caption\"");
                try std.testing.expectEqualStrings("", app.draft(plain).text());
                workspace.main_view = .timeline;
            },
        }
        try linger(&app);
        try std.testing.expect(workspace.staged_attachment == null and !app.tester.hasText(waiting_picture));
        try std.testing.expectEqual(before + @intFromBool(way == .sent), app.hub.count("/media/v3/upload"));
        if (way == .room) {
            // The text is back where it was written.
            try app.open(plain);
            try std.testing.expectEqualStrings("a caption", app.draft(plain).text());
        }
    }
}

test "what is written while a sent picture still loads stays out of its caption" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    workspace.customization.chat.auto_pictures = false;
    const png = try samplePng(12, 34);
    defer gpa.free(png);
    const path = try sampleFile(&app, "slow.png", png);
    defer gpa.free(path);

    var done = try stageSlow(&app, path);
    write(&app, "for everyone");
    try app.click("Send");
    try app.useTool("from bob", "Reply to message");
    write(&app, "only for bob");
    // Another attachment does not take its place.
    try std.testing.expect(!workspace.stageAttachment(io, path));
    done.store(true, .release);
    var content = try app.sent(2);
    try App.expectContains(content, "\"body\":\"for everyone\"");
    try std.testing.expect(std.mem.find(u8, content, "m.relates_to") == null);
    try std.testing.expectEqualStrings("only for bob", app.draft(plain).text());
    try app.click("Send");
    content = try app.sent(3);
    try App.expectContains(content, "only for bob");
    try App.expectContains(content, "m.in_reply_to");

    // What is sent before the picture goes on its own too, as a reply and without one.
    done = try stageSlow(&app, path);
    write(&app, "second caption");
    try app.click("Send");
    try app.useTool("from bob", "Reply to message");
    write(&app, "second reply");
    try app.click("Send");
    content = try app.sent(4);
    try App.expectContains(content, "second reply");
    try App.expectContains(content, "m.in_reply_to");
    write(&app, "just a text");
    try app.click("Send");
    content = try app.sent(5);
    try App.expectContains(content, "\"body\":\"just a text\"");
    try App.expectContains(content, "\"msgtype\":\"m.text\"");
    try std.testing.expect(app.tester.hasText(waiting_picture));
    done.store(true, .release);
    content = try app.sent(6);
    try App.expectContains(content, "\"body\":\"second caption\"");
    try std.testing.expect(std.mem.find(u8, content, "m.relates_to") == null);
    try linger(&app);
    try std.testing.expectEqual(2, app.hub.count("/media/v3/upload"));
}

test "a picture that waits to be sent can be canceled or fail, and its text comes back beside a newer one" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    workspace.customization.chat.auto_pictures = false;
    const png = try samplePng(12, 34);
    defer gpa.free(png);
    const path = try sampleFile(&app, "slow.png", png);
    defer gpa.free(path);

    const done = try stageSlow(&app, path);
    write(&app, "a caption");
    try app.click("Send");
    try app.press("Cancel sending");
    try std.testing.expectEqualStrings("a caption", app.draft(plain).text());
    try std.testing.expect(app.tool("Remove") != null and !app.tester.hasText(waiting_picture));

    try app.click("Send");
    write(&app, "newer");
    try app.press("Cancel sending");
    try std.testing.expectEqualStrings("newer", app.draft(plain).text());
    try std.testing.expect(app.tester.containsText("a caption"));
    // The newer text was not written for the picture.
    try app.click("Send");
    const content = try app.sent(2);
    try App.expectContains(content, "\"body\":\"newer\"");
    try App.expectContains(content, "\"msgtype\":\"m.text\"");
    app.frame();
    try std.testing.expectEqualStrings("a caption", app.draft(plain).text());

    // An answer must not take it over either.
    try app.click("Send");
    try app.useTool("from bob", "Reply to message");
    try app.press("Cancel sending");
    try std.testing.expectEqualStrings("", app.draft(plain).text());
    app.tester.key(.escape);
    _ = app.tester.shortcut(.{ .key = ui.Shortcut.escape });
    app.frame();
    app.frame();
    try std.testing.expectEqualStrings("a caption", app.draft(plain).text());

    try app.click("Send");
    write(&app, "newest");
    // Nothing can be queued.
    workspace.worker.storage_failed = true;
    done.store(true, .release);
    app.frame();
    workspace.worker.storage_failed = false;
    try std.testing.expect(workspace.staged_attachment != null and !app.tester.hasText(waiting_picture));
    try std.testing.expectEqualStrings("newest", app.draft(plain).text());
    try linger(&app);
    try std.testing.expectEqual(0, app.hub.count("/media/v3/upload"));
    // Leaving the room loses neither text.
    try app.open(other);
    try app.open(plain);
    try std.testing.expectEqualStrings("a caption\nnewest", app.draft(plain).text());
}

test "an attachment goes with its Remove button, its room and the session" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    const workspace = &app.state.workspace;
    const png = try samplePng(8, 8);
    defer gpa.free(png);
    app.tester.clipboard_image = png;
    for (0..3) |way| {
        app.tester.paste();
        app.frame();
        try std.testing.expect(workspace.staged_attachment != null);
        switch (way) {
            0 => try app.press("Remove"),
            1 => {
                // The room that is open already keeps it.
                try app.open(plain);
                try std.testing.expect(workspace.staged_attachment != null);
                try app.open(other);
            },
            else => {
                try desktop.clickSignOut(&app.tester);
                try desktop.settleRequest(&app.state, &app.tester);
            },
        }
        try std.testing.expect(workspace.staged_attachment == null);
        app.frame();
        try std.testing.expect(!app.tester.hasText("image.png"));
    }
}

test "a reply says over its header what it answers, and a click goes there" {
    var app: App = undefined;
    try app.start(1160);
    defer app.deinit();
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"in between\"}");
    try app.hub.receiveMessage(plain, bob, "{\"msgtype\":\"m.text\",\"body\":\"the reply\",\"m.relates_to\":{\"m.in_reply_to\":{\"event_id\":\"$event0\"}}}");
    try app.waitText("the reply");
    const line = app.tool("Answer to " ++ bob ++ ": from bob") orelse return error.MissingLine;
    const reply = app.place("the reply").?;
    try std.testing.expect(line.y + line.h <= reply.y - 20 and line.x == reply.x);
    app.tester.click(line.x + 30, line.y + line.h / 2);
    app.frame();
    try std.testing.expect(app.state.workspace.search.isTarget("$event0"));
}
