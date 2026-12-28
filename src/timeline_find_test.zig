//! Find in the open conversation, against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const App = @import("moderation_test.zig").App;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";

/// A room with "from bob" and a few more messages. "needle" is in three of them.
fn start(app: *App) !void {
    try app.start(null, "");
    errdefer app.deinit();
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"the first Needle\"}");
    try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"hay\"}");
    try app.hub.receiveMessage(room, bob, "{\"msgtype\":\"m.text\",\"body\":\"second needle\"}");
    try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"NEEDLE again\"}");
    try app.waitText("NEEDLE again");
}

fn find(app: *App, term: Text) void {
    _ = app.tester.shortcut(.{ .key = 'f', .cmd = true });
    app.frame();
    app.tester.typeText(term);
    app.frame();
}

fn composer(app: *App) u64 {
    return app.state.workspace.drafts.getPtr(room).?.buffer.last_id;
}

test "Ctrl+F finds in the open conversation, Enter goes through the matches, and Escape returns to the composer" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const workspace = &app.state.workspace;
    find(&app, "needle");
    try expectEqual(.timeline, workspace.main_view);
    try expect(workspace.find.is_open);
    try expectEqualStrings("needle", workspace.find.query.text());
    try expect(app.tester.hasText("1 / 3"));

    app.tester.key(.enter);
    app.frame();
    try expect(app.tester.hasText("2 / 3"));
    app.tester.ctx.input.shift = true;
    app.tester.key(.enter);
    app.tester.ctx.input.shift = false;
    app.frame();
    try expect(app.tester.hasText("1 / 3"));
    // Around the ends.
    try app.clickLabel("Previous match (Shift+Enter)");
    try expect(app.tester.hasText("3 / 3"));
    try app.clickLabel("Next match (Enter)");
    try expect(app.tester.hasText("1 / 3"));

    app.escape();
    try expect(!workspace.find.is_open);
    try expect(!app.tester.hasText("1 / 3"));
    try expectEqual(composer(&app), app.tester.ctx.focus);
    // Nothing was asked of the server.
    try expectEqual(0, app.hub.count("/search"));
}

test "find matches senders, tells when there is nothing, and leaves out deleted text" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const query = &app.state.workspace.find.query;
    find(&app, "CAROL");
    try expect(app.tester.hasText("1 / 2"));
    query.set("@bob:matrix");
    app.frame();
    try expect(app.tester.hasText("1 / 3"));
    // The server alone would match everyone.
    query.set("matrix.test");
    app.frame();
    try expect(app.tester.hasText("No matches"));
    app.tester.key(.enter);
    app.frame();
    try expect(app.tester.hasText("No matches"));

    query.set("needle");
    app.frame();
    try expect(app.tester.hasText("1 / 3"));
    try app.hub.receive(room, bob, "m.room.redaction", "{\"redacts\":\"$event1\"}");
    try app.waitText("1 / 2");
}

test "a match far up scrolls into view" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    app.tester.resize(1160, 600);
    // All in the first page of the timeline.
    for (0..36) |_| try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"filler\"}");
    try app.hub.receiveMessage(room, carol, "{\"msgtype\":\"m.text\",\"body\":\"the end\"}");
    try app.waitText("the end");
    try expect(!app.tester.hasText("the first Needle"));
    find(&app, "first needle");
    try app.waitText("the first Needle");
    try expect(app.tester.hasText("1 / 1"));
}

test "every theme marks the active match apart from the others" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    find(&app, "needle");
    for (0..design.presets.len) |preset| {
        app.state.gallery.preset = preset;
        app.frame();
        var matches: usize = 0;
        var active: usize = 0;
        const warning = design.presets[preset].tokens.warning;
        for (app.tester.ctx.nodes.items) |node| {
            const color = node.style.background orelse continue;
            if (std.meta.eql(color, warning.alpha(0.10))) matches += 1;
            if (std.meta.eql(color, warning.alpha(0.22))) active += 1;
        }
        try expectEqual(2, matches);
        try expectEqual(1, active);
    }
}

test "All rooms takes the query to the full search, which is not sent before Enter" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const workspace = &app.state.workspace;
    find(&app, "needle");
    try app.click("All rooms");
    try expectEqual(.search, workspace.main_view);
    try expectEqualStrings("needle", workspace.search.query.text());
    try expect(workspace.search.all_rooms);
    try expect(!workspace.find.is_open);
    try expectEqual(0, app.hub.count("/search"));

    // There Ctrl+F stays with the full search, and Escape goes back to the composer.
    _ = app.tester.shortcut(.{ .key = 'f', .cmd = true });
    app.frame();
    try expectEqual(.search, workspace.main_view);
    try expect(!workspace.find.is_open);
    app.escape();
    try expectEqual(.timeline, workspace.main_view);
    try expectEqual(composer(&app), app.tester.ctx.focus);
}

test "another room starts without the find of the last one, and the shortcut and the palette open it" {
    var app: App = undefined;
    try start(&app);
    defer app.deinit();
    const workspace = &app.state.workspace;
    find(&app, "needle");
    workspace.pending_select = try std.heap.c_allocator.dupe(u8, other);
    app.frame();
    try expect(!workspace.find.is_open);
    try expectEqualStrings("", workspace.find.query.text());

    _ = app.tester.shortcut(.{ .key = 'f', .cmd = true });
    app.frame();
    try expect(workspace.find.is_open);
    try expectEqual(workspace.find.query.last_id, app.tester.ctx.focus);
    app.escape();
    _ = app.tester.shortcut(.{ .key = 'p', .cmd = true, .shift = true });
    app.frame();
    app.tester.typeText("find in");
    app.frame();
    try app.click("Find in this room");
    try expect(workspace.find.is_open and !workspace.command_palette_open);
    try expectEqual(workspace.find.query.last_id, app.tester.ctx.focus);
}
