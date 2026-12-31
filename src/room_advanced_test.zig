//! History visibility, guests, encryption, permissions and requests to join in the settings of a room,
//! against the loopback homeserver.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const moderation_test = @import("moderation_test.zig");
const App = moderation_test.App;
const Party = moderation_test.Party;
const lastBody = moderation_test.lastBody;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const eve = "@eve:matrix.test";
const room = "!room:matrix.test";
const space = "!space:matrix.test";
const rooms_path = "/_matrix/client/v3/rooms/%21room%3Amatrix.test/";
const put_state = "PUT " ++ rooms_path ++ "state/";
const admin = "{\"users\":{\"" ++ alice ++ "\":100}}";
const guest = "{\"users\":{\"" ++ bob ++ "\":100}}";

fn manage(app: *App, id: Text, tab: @FieldType(@import("ui/Moderation.zig"), "full_tab")) void {
    app.state.workspace.side_panel_open = false;
    app.state.workspace.manage(id, tab);
    app.frame();
}

fn addSpace(app: *App) !void {
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = space, .encrypted = false, .members = &.{alice} });
    }
    try app.hub.setState(space, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(space, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(space, "m.room.power_levels", "", alice, admin);
    try app.hub.setState(space, "m.room.name", "", alice, "{\"name\":\"Garden\"}");
    for (0..4000) |_| {
        app.frame();
        for (app.state.workspace.worker.rooms.spaces) |s| if (std.mem.eql(u8, s.title, "Garden")) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "who can read the history is chosen, saved, and shown once the sync has it" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    const path = put_state ++ "m.room.history_visibility";
    manage(&app, room, .advanced);
    // Without the event, rooms share their history.
    try app.waitText("All members");
    try expectEqual(.shared, app.state.workspace.moderation.state().?.history.?);

    try app.click("Members since they joined");
    try expectEqual(0, app.hub.count(path));
    app.escape();
    try expect(!app.tester.hasText("Save who can read") and app.state.workspace.managed_id != null);
    try app.click("Members since they joined");
    try app.click("Save who can read");
    try app.waitGone("Save who can read");
    try expectEqualStrings("{\"history_visibility\":\"joined\"}", try lastBody(&app.hub, path));
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.moderation.state().?.history == .joined) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;

    try app.click("Anyone");
    try expect(app.tester.hasText("Anyone will be able to read new messages, without an account and without joining."));
    app.hub.fault = .{ .match = path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try app.click("Save who can read");
    try app.waitText("Could not change who can read the history: not allowed");
    try expectEqual(2, app.hub.count(path));
}

test "guests are allowed and forbidden again" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    const path = put_state ++ "m.room.guest_access";
    manage(&app, room, .advanced);
    try app.waitText("Security and options");
    try app.click("Allow guests");
    try app.waitText("Guest access: people without an account can join, if the room is public.");
    try expectEqualStrings("{\"guest_access\":\"can_join\"}", try lastBody(&app.hub, path));
    try app.click("Allow guests");
    try app.waitText("Guest access: only people with an account can join.");
    try expectEqualStrings("{\"guest_access\":\"forbidden\"}", try lastBody(&app.hub, path));
}

test "without the power for it, the settings only say how things are" {
    var app: App = undefined;
    try app.start(bob, guest);
    defer app.deinit();
    try app.hub.setState(room, "m.room.history_visibility", "", bob, "{\"history_visibility\":\"invited\"}");
    try app.hub.setState(room, "m.room.guest_access", "", bob, "{\"guest_access\":\"can_join\"}");
    try app.hub.setState(room, "m.room.member", eve, eve, "{\"membership\":\"knock\"}");
    manage(&app, room, .advanced);
    try app.waitText("Members since they were invited");
    try app.waitText("Guest access: people without an account can join, if the room is public.");
    try expect(app.tester.hasText("Room version 11"));
    for ([_]Text{ "All members", "Anyone", "Upgrade room…" }) |label| try expect(!app.tester.hasText(label));
    // Read-only switches are not interactive controls.
    try expect(!app.hasLabel("Allow guests") and !app.hasLabel("End-to-end encryption"));
    try app.click("Permissions");
    try expect(app.tester.hasText("Ban people") and !app.tester.hasText("Edit permissions"));
    // Everyone may invite here, and only bob may remove.
    try app.waitText("Join requests (1)");
    try app.click("Join requests (1)");
    try expect(app.tester.hasText("Approve") and !app.tester.hasText("Reject"));
    try app.hub.setState(room, "m.room.power_levels", "", bob, "{\"invite\":50,\"users\":{\"" ++ bob ++ "\":100}}");
    try app.waitText("You are not allowed to answer these requests.");
    try expect(!app.tester.hasText("Approve"));
    app.escape();
    try expect(app.state.workspace.managed_id == null);
    for (app.tester.ctx.a11y_items.items) |item| try expect(!std.mem.eql(u8, item.label, "Join requests (1)"));
}

test "encryption is enabled after a question, and then cannot be turned off" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    const path = put_state ++ "m.room.encryption";
    manage(&app, room, .advanced);
    try app.waitText("End-to-end encryption");
    try app.click("End-to-end encryption");
    try expect(app.tester.hasText("Once enabled, encryption cannot be turned off in this room."));
    try app.click("Cancel");
    try expectEqual(0, app.hub.count(path));
    try app.click("End-to-end encryption");
    try app.click("Confirm encryption");
    try app.waitText("Encrypted (cannot be disabled)");
    try expectEqual(1, app.hub.count(path));
    try expectEqualStrings("{\"algorithm\":\"m.megolm.v1.aes-sha2\"}", try lastBody(&app.hub, path));
    try expect(!app.hasLabel("End-to-end encryption") and !app.tester.hasText("Confirm encryption"));
}

test "a Space has no history, guests or encryption to set, and the worker refuses to encrypt it" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    try addSpace(&app);
    manage(&app, space, .advanced);
    try app.waitText("Room version 11");
    for ([_]Text{ "Who can read the history", "Allow guests", "End-to-end encryption", "Upgrade room…" }) |label| try expect(!app.tester.hasText(label));

    const ws = &app.state.workspace;
    const id = ws.worker.submit(.{ .enable_encryption = .{ .room_id = space } }).?;
    var done = false;
    for (0..4000) |_| {
        app.frame();
        done = !ws.worker.hasPendingActions() and ws.worker.next_request_id > id and ws.worker.isSyncWaiting();
        if (done) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(done);
    try expectEqual(0, app.hub.count("m.room.encryption"));
}

test "the worker never replaces the encryption that a room already has" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, admin);
    try party.synced(alice);
    // Set elsewhere, and not synced yet.
    try party.hub.setState(room, "m.room.encryption", "", bob, "{\"algorithm\":\"m.megolm.v1.aes-sha2\",\"rotation_period_ms\":1000}");
    try party.expect(.{ .enable_encryption = .{ .room_id = room } }, null);
    try expectEqual(0, party.hub.count("PUT "));
}

const rich_levels = "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":25},\"events\":{\"m.room.name\":60,\"org.example.vote\":7},\"ban\":50,\"notifications\":{\"room\":50,\"org.example.loud\":3},\"org.example.big\":123456789012345678901234567890,\"org.example.note\":{\"keep\":[true,null]}}";

test "new levels go into what the server has, and everything else stays as it is" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, rich_levels);
    try party.synced(alice);
    const path = put_state ++ "m.room.power_levels";
    try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{
        .{ .threshold = .ban, .level = 75 },
        .{ .threshold = .events_default, .level = -5 },
        .{ .threshold = .notify_room, .level = 20 },
        .{ .threshold = .room_topic, .level = 40 },
    } } }, null);
    const expected = "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":25},\"events\":{\"m.room.name\":60,\"org.example.vote\":7,\"m.room.topic\":40},\"ban\":75,\"notifications\":{\"room\":20,\"org.example.loud\":3},\"org.example.big\":123456789012345678901234567890,\"org.example.note\":{\"keep\":[true,null]},\"events_default\":-5}";
    try expectEqualStrings(expected, try lastBody(&party.hub, path));

    // What is there already is not sent again.
    try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{.{ .threshold = .ban, .level = 75 }} } }, null);
    try expectEqual(1, party.hub.count(path));
    try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{.{ .threshold = .ban, .level = 101 }} } }, .forbidden);
    try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{.{ .threshold = .ban, .level = 1 << 53 }} } }, .invalid_request);
    try party.hub.setState(room, "m.room.power_levels", "", bob, "{\"kick\":\"everyone\"}");
    try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{.{ .threshold = .ban, .level = 10 }} } }, .unusable_power_levels);
    try expectEqual(1, party.hub.count(path));
}

test "a level above the own one stays, whatever the room version checks" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    const levels = "{\"users\":{\"" ++ alice ++ "\":60},\"state_default\":50,\"ban\":90,\"notifications\":{\"room\":80}}";
    try party.hub.setState(room, "m.room.create", "", bob, "{\"room_version\":\"5\",\"creator\":\"" ++ bob ++ "\"}");
    try party.hub.setState(room, "m.room.power_levels", "", bob, levels);
    try party.synced(alice);
    for ([_]Inbox.Moderation.LevelChange{
        .{ .threshold = .ban, .level = 50 },
        .{ .threshold = .notify_room, .level = 50 },
        .{ .threshold = .invite, .level = 61 },
    }) |change| try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{change} } }, .forbidden);
    try expectEqual(0, party.hub.count("PUT "));
    try party.expect(.{ .set_power_levels = .{ .room_id = room, .changes = &.{.{ .threshold = .invite, .level = 60 }} } }, null);
}

test "the permissions are edited, checked while typing, and keep changes from elsewhere" {
    var app: App = undefined;
    try app.start(alice, "{\"users\":{\"" ++ alice ++ "\":60},\"redact\":90,\"events\":{\"org.example.vote\":7}}");
    defer app.deinit();
    const moderation = &app.state.workspace.moderation;
    const fields = &moderation.level_fields;
    const at = struct {
        fn of(threshold: Inbox.Moderation.Threshold) usize {
            return @backingInt(threshold);
        }
    }.of;
    const path = put_state ++ "m.room.power_levels";
    manage(&app, room, .permissions);
    try app.waitText("Edit permissions");
    for ([_]Text{ "Send messages", "Default user role", "Change room settings", "Invite people", "Remove people", "Ban people", "Delete messages of others", "Notify everyone with @room", "Send reactions", "Change room name", "Pin messages", "Change permissions", "50 · Moderator" }) |label| try expect(app.tester.hasText(label));
    try app.click("Edit permissions");
    // Out of reach, so it has no field.
    try expect(app.tester.hasText("90") and fields[at(.redact)].last_id == 0);

    for ([_]Text{ "", "ten", "1.5", "+5", "99999999999999999999", "9007199254740992" }) |wrong| {
        fields[at(.invite)].set(wrong);
        app.frame();
        try expect(app.tester.hasText("Enter a whole number."));
        try app.click("Save permissions");
    }
    fields[at(.invite)].set("61");
    app.frame();
    try expect(app.tester.hasText("Your own level is 60, so you cannot go higher."));
    try app.click("Save permissions");
    try expectEqual(0, app.hub.count(path));

    // Meanwhile someone else changes another level.
    try app.hub.setState(room, "m.room.power_levels", "", bob, "{\"users\":{\"" ++ alice ++ "\":60},\"redact\":90,\"events\":{\"org.example.vote\":7},\"kick\":40}");
    for (0..4000) |_| {
        app.frame();
        if (moderation.state().?.levels.?.values[at(.kick)] == 40) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    fields[at(.invite)].set(" 50 ");
    app.frame();
    try app.click("Save permissions");
    try app.waitText("Edit permissions");
    try expectEqualStrings("{\"users\":{\"" ++ alice ++ "\":60},\"redact\":90,\"events\":{\"org.example.vote\":7},\"kick\":40,\"invite\":50}", try lastBody(&app.hub, path));

    try app.click("Edit permissions");
    app.escape();
    try expect(app.tester.hasText("Edit permissions") and app.state.workspace.managed_id != null);
}

test "a request to join shows who asks and why, and is approved or rejected" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    app.state.workspace.side_panel_open = false;
    try app.hub.setState(room, "m.room.member", eve, eve, "{\"membership\":\"knock\",\"displayname\":\"Eve\",\"reason\":\"We met at the fair\"}");
    try app.hub.setState(room, "m.room.member", "@mallory:matrix.test", "@mallory:matrix.test", "{\"membership\":\"knock\"}");
    // The header of the room leads there.
    for (0..4000) |_| {
        app.frame();
        if (app.clickLabel("Join requests (2)")) |_| break else |_| {}
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expect(app.state.workspace.managed_id != null);
    for ([_]Text{ "Eve", eve, "We met at the fair", "@mallory:matrix.test" }) |text| try app.waitText(text);

    // The first is the one of eve.
    const first = app.tester.findText("Eve").?.y < app.tester.findText("@mallory:matrix.test").?.y;
    try expect(first);
    try app.click("Approve");
    try app.waitText("Join requests (1)");
    try expectEqualStrings("{\"user_id\":\"" ++ eve ++ "\"}", try lastBody(&app.hub, "POST " ++ rooms_path ++ "invite"));

    app.state.workspace.moderation.knock_reason.set("Members only");
    app.frame();
    app.hub.fault = .{ .match = "/kick", .status = "500 Internal Server Error" };
    try app.click("Reject");
    try app.waitText("Could not reject the request: server error");
    try app.click("Retry");
    try app.waitText("Nobody asks to join.");
    try expectEqualStrings("{\"user_id\":\"@mallory:matrix.test\",\"reason\":\"Members only\"}", try lastBody(&app.hub, "POST " ++ rooms_path ++ "kick"));
    try expectEqual(1, app.hub.count(rooms_path ++ "invite"));
}

test "the new pages of the room settings fit every theme and width" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    const ws = &app.state.workspace;
    const t = &app.tester;
    try app.hub.setState(room, "m.room.member", eve, eve, "{\"membership\":\"knock\",\"displayname\":\"Eve\",\"reason\":\"We met at the fair\"}");
    const Page = struct { @FieldType(@import("ui/Moderation.zig"), "full_tab"), Text, []const Text };
    for (0..design.presets.len) |preset| for ([_][2]f32{ .{ 1440, 900 }, .{ 1040, 720 }, .{ 700, 700 }, .{ 375, 700 } }) |size| {
        app.state.gallery.preset = preset;
        t.resize(size[0], size[1]);
        ws.show_room = true;
        for ([_]Page{
            .{ .advanced, "Who can read the history", &.{ "Anyone", "Members since they were invited", "Security and options", "Allow guests", "End-to-end encryption", "Upgrade room…" } },
            .{ .permissions, "Edit permissions", &.{ "Edit permissions", "Notify everyone with @room", "Change room name" } },
            .{ .roles, "New role…", &.{ "New role…", "Edit role", "100 · Admin" } },
            .{ .requests, "Approve", &.{ "Approve", "Reject", "We met at the fair" } },
        }) |page| {
            manage(&app, room, page[0]);
            try app.waitText(page[1]);
            const margin: f32 = if (size[0] < 780) 8 else 24;
            for (page[2]) |label| {
                const rect = t.findText(label) orelse return error.Missing;
                try expect(rect.w > 0 and rect.x >= margin and rect.x + rect.w <= size[0] - margin);
            }
            if (page[0] == .permissions) {
                try app.click("Edit permissions");
                for (std.enums.values(Inbox.Moderation.Threshold), ws.moderation.level_fields) |threshold, field| {
                    if (!threshold.appliesTo(false)) continue;
                    const rect = t.ctx.rects.get(field.last_id) orelse return error.Missing;
                    try expect(rect.w >= 60 and rect.x + rect.w <= size[0] - margin);
                }
                app.escape();
            }
            app.escape();
            try expect(ws.managed_id == null);
        }
    };
}

const role_path = put_state ++ Inbox.Moderation.role_event;
const member_path = put_state ++ Inbox.Moderation.member_event ++ "/bob%3Amatrix.test";
const levels_path = put_state ++ "m.room.power_levels";

test "the highest role is the power level, the others are noted, and half a change gives no rights" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, admin);
    try party.hub.setState(room, Inbox.Moderation.role_event, "", alice, "{\"25\":{\"name\":\"Helper\"},\"10\":{\"name\":\"Guest\"},\"-1\":{\"name\":\"Muted\"}}");
    try party.synced(alice);
    const set = struct {
        fn set(p: *Party, level: i64, on: bool, kind: ?Inbox.Action.Failure.Kind) !void {
            try p.expect(.{ .set_role = .{ .room_id = room, .user_id = bob, .level = level, .on = on } }, kind);
        }
        fn levels(p: *Party, level: Text) !void {
            var buffer: [200]u8 = undefined;
            try expectEqualStrings(try std.fmt.bufPrint(&buffer, "{{\"users\":{{\"" ++ alice ++ "\":100{s}}}}}", .{level}), try lastBody(&p.hub, levels_path));
        }
    };
    try set.set(&party, 25, true, null);
    try set.levels(&party, ",\"" ++ bob ++ "\":25");
    // One role needs no note.
    try expectEqual(0, party.hub.count(member_path));
    try set.set(&party, 10, true, null);
    try expectEqualStrings("{\"levels\":[10]}", try lastBody(&party.hub, member_path));
    try expectEqual(1, party.hub.count(levels_path));

    // The note comes first, so without it no rights are given.
    party.hub.fault = .{ .match = member_path, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try set.set(&party, 50, true, .forbidden);
    try expectEqual(1, party.hub.count(levels_path));
    try set.set(&party, 50, true, null);
    try expectEqualStrings("{\"levels\":[25,10]}", try lastBody(&party.hub, member_path));
    try set.levels(&party, ",\"" ++ bob ++ "\":50");

    // Rights go first, and a retry finishes the rest.
    party.hub.fault = .{ .match = member_path, .status = "502 Bad Gateway", .body = "{}" };
    try set.set(&party, 50, false, .server);
    try set.levels(&party, ",\"" ++ bob ++ "\":25");
    try set.set(&party, 50, false, null);
    try expectEqualStrings("{\"levels\":[10]}", try lastBody(&party.hub, member_path));

    // A role below the default one stands alone.
    try set.set(&party, -1, true, null);
    try set.levels(&party, ",\"" ++ bob ++ "\":-1");
    try expectEqualStrings("{\"levels\":[]}", try lastBody(&party.hub, member_path));

    // What is noted above the level gives nothing, and neither does a role that the room does not have.
    try party.hub.setState(room, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":25}}");
    try party.hub.setState(room, Inbox.Moderation.member_event, "bob:matrix.test", alice, "{\"levels\":[100,50,20,\"x\"]}");
    try set.set(&party, 25, false, null);
    try set.levels(&party, "");
}

test "a role is written into those of the room, and what is unknown of them stays" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, admin);
    try party.synced(alice);
    // The first role of a room.
    try party.expect(.{ .describe_role = .{ .room_id = room, .level = 25, .name = "Helper", .color = 0x00ff0a } }, null);
    try expectEqualStrings("{\"25\":{\"name\":\"Helper\",\"color\":\"#00ff0a\"}}", try lastBody(&party.hub, role_path));

    const theirs = "{\"9\":{\"name\":\"Nine\"},\"25\":{\"name\":\"Old\",\"color\":\"#ffffff\",\"icon\":{\"key\":\"x\"}},\"org.example\":1}";
    try party.hub.setState(room, Inbox.Moderation.role_event, "", bob, theirs);
    try party.expect(.{ .describe_role = .{ .room_id = room, .level = 25, .name = "New" } }, null);
    try expectEqualStrings("{\"9\":{\"name\":\"Nine\"},\"25\":{\"name\":\"New\",\"icon\":{\"key\":\"x\"}},\"org.example\":1}", try lastBody(&party.hub, role_path));
    try party.expect(.{ .forget_role = .{ .room_id = room, .level = 25 } }, null);
    try expectEqualStrings("{\"9\":{\"name\":\"Nine\"},\"org.example\":1}", try lastBody(&party.hub, role_path));

    // Nothing to forget, and nothing that no client could read.
    try party.expect(.{ .forget_role = .{ .room_id = room, .level = 25 } }, null);
    try party.expect(.{ .describe_role = .{ .room_id = room, .level = 25, .name = "" } }, .invalid_request);
    try party.expect(.{ .describe_role = .{ .room_id = room, .level = 25, .name = &@as([101]u8, @splat('n')) } }, .invalid_request);
    try party.expect(.{ .describe_role = .{ .room_id = room, .level = 1 << 53, .name = "Far" } }, .invalid_request);
    try expectEqual(3, party.hub.count(role_path));

    // Any level can be given.
    try party.expect(.{ .set_role = .{ .room_id = room, .user_id = bob, .level = 25 } }, null);
    try expectEqualStrings("{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":25}}", try lastBody(&party.hub, put_state ++ "m.room.power_levels"));
}

test "a role is made, given to a member, renamed and deleted" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    const moderation = &app.state.workspace.moderation;
    manage(&app, room, .roles);
    try app.waitText("New role…");
    for ([_]Text{ "100 · Admin", "50 · Moderator", "0 · User" }) |label| try expect(app.tester.hasText(label));
    // Role rows show compact permission counts and an info button opening the organized permissions modal.
    try expect(!app.tester.hasText("Send messages · Change room settings"));
    try app.clickLabel("Permissions of User");
    try app.waitText("Role permissions");
    try expect(app.tester.hasText("Allowed") and app.tester.hasText("Not allowed") and app.tester.hasText("Send messages"));
    app.escape();
    try expect(!app.tester.hasText("Role permissions") and app.state.workspace.managed_id != null);
    try app.click("New role…");
    moderation.role_name.set(" Helper ");
    for ([_]struct { Text, Text }{ .{ "x", "Enter a whole number." }, .{ "101", "Your own level is 100, so you cannot go higher." }, .{ "50", "Another role has this level." } }) |wrong| {
        moderation.role_level.set(wrong[0]);
        app.frame();
        try expect(app.tester.hasText(wrong[1]));
        try app.click("Save role");
    }
    try expectEqual(0, app.hub.count(role_path));
    moderation.role_level.set("25");
    app.frame();
    try app.click("Emerald");
    try app.click("Save role");
    try app.waitText("25 · Helper");
    try app.waitGone("Save role");
    try expectEqualStrings("{\"25\":{\"name\":\"Helper\",\"color\":\"#2e9e6b\"}}", try lastBody(&app.hub, role_path));
    app.escape();
    app.state.workspace.side_panel_open = true;
    try app.waitText("Robert");

    try app.click("Robert");
    try app.waitLabel("Add a role");
    try app.clickLabel("Add a role");
    app.tester.key(.enter);
    app.frame();
    try expect(moderation.role_picker and app.hasLabel("Admin") and !app.tester.hasText("Confirm role"));
    // The search has the keyboard, and Enter gives the first that fits.
    app.tester.typeText("HELP");
    app.frame();
    try expect(app.hasLabel("Helper") and !app.hasLabel("Moderator"));
    app.tester.key(.enter);
    try app.waitLabel("Take the role Helper away");
    try expect(!app.tester.hasText("Confirm role"));
    // The list stays open for the next role. The highest one is the power level, and the other is kept.
    moderation.role_search.set("");
    app.frame();
    try expect(!app.hasLabel("Helper"));
    try app.clickLabel("Moderator");
    try app.waitLabel("Take the role Moderator away");
    try app.waitLabel("Take the role Helper away");
    try expectEqualStrings("{\"levels\":[25]}", try lastBody(&app.hub, member_path));
    // Escape closes the list before the card.
    app.escape();
    try expect(!moderation.role_picker and moderation.member != null);
    try app.clickLabel("Take the role Moderator away");
    try app.waitGone("Moderator");
    try app.waitLabel("Take the role Helper away");
    app.escape();
    // Beside the name in the list too.
    try app.waitText("Helper");

    manage(&app, room, .roles);
    try app.waitText("25 · Helper");
    const helper = moderation.state().?.role(25).?;
    try expectEqual(0x2e9e6b, helper.color.?);
    moderation.role_edit = .{ .level = 25, .color = helper.color };
    moderation.role_name.set("Guide");
    app.frame();
    try app.click("Own color");
    moderation.picker.text.set("");
    moderation.picker.text.focus();
    app.frame();
    app.tester.typeText("#1af");
    app.frame();
    try app.click("Save role");
    try app.waitText("25 · Guide");
    try app.waitGone("Save role");
    try expectEqual(0x11aaff, moderation.state().?.role(25).?.color.?);
    moderation.role_edit = .{ .level = 25, .color = null };
    app.frame();
    // Escape closes the form first.
    app.escape();
    try expect(moderation.role_edit == null and app.state.workspace.managed_id != null);
    moderation.role_edit = .{ .level = 25, .color = null };
    app.frame();
    try app.click("Delete role");
    try app.waitGone("25 · Guide");
    try app.waitGone("Save role");
    app.escape();
    app.state.workspace.side_panel_open = true;
    // Only the name is gone.
    try app.waitText("25");
    try expectEqual(25, moderation.state().?.power(bob).?.level.?);
}

test "roles of strangers are checked, and without the power for it they only show" {
    var app: App = undefined;
    try app.start(bob, guest);
    defer app.deinit();
    try app.hub.setState(room, Inbox.Moderation.role_event, "", bob, "{\"100\":{\"name\":\"Captain\",\"color\":\"red\"},\"+7\":{\"name\":\"Plus\"},\"07\":{\"name\":\"Zero\"},\"9007199254740992\":{\"name\":\"Far\"},\"8\":\"text\",\"9\":{\"name\":5,\"color\":\"#12345\"},\"10\":{\"name\":\"Ten\",\"color\":\"#ABCDEF\"}}");
    manage(&app, room, .roles);
    try app.waitText("100 · Captain");
    try expect(app.tester.hasText("9") and !app.tester.hasText("9 · 9"));
    const roles = app.state.workspace.moderation.state().?.roles;
    for ([_]i64{ 100, 50, 10, 9, 0 }, roles) |level, role| try expectEqual(level, role.level);
    try expect(roles[0].color == null and roles[3].name == null and roles[3].color == null);
    try expectEqual(0xabcdef, roles[2].color.?);
    for ([_]Text{ "New role…", "Edit role" }) |label| try expect(!app.tester.hasText(label));
}

test "the arrow keys keep the chosen role of a long list in view" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    var tags: std.ArrayList(u8) = .empty;
    defer tags.deinit(std.testing.allocator);
    for (1..41) |level| try tags.print(std.testing.allocator, "{s}\"{d}\":{{\"name\":\"Team {d}\"}}", .{ if (level == 1) "{" else ",", level, level });
    try tags.append(std.testing.allocator, '}');
    try app.hub.setState(room, Inbox.Moderation.role_event, "", alice, tags.items);
    try app.click("Robert");
    try app.waitLabel("Add a role");
    for (0..4000) |_| {
        app.frame();
        if (app.state.workspace.moderation.state().?.member.?.offers.len == 42) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try app.clickLabel("Add a role");
    const field = app.tester.ctx.rects.get(app.state.workspace.moderation.role_search.last_id).?;
    const inView = struct {
        fn inView(t: *ui.Tester, label: Text, top: f32) bool {
            const rect = t.findText(label) orelse return false;
            return rect.y >= top and rect.y + rect.h <= top + 7 * 34 + 8;
        }
    }.inView;
    for (0..20) |_| app.tester.key(.down);
    app.frame();
    // After the two usual ones.
    try expect(inView(&app.tester, "Team 22", field.y + field.h) and !inView(&app.tester, "Moderator", field.y + field.h));
    for (0..20) |_| app.tester.key(.up);
    app.frame();
    try expect(inView(&app.tester, "Moderator", field.y + field.h));
}

test "role icons are saved, cleared cleanly, and Space roles inherit into child rooms with override and revert" {
    var app: App = undefined;
    try app.start(alice, admin);
    defer app.deinit();
    const space_id = "!garden:matrix.test";
    {
        app.hub.mutex.lockUncancelable(io);
        defer app.hub.mutex.unlock(io);
        try app.hub.rooms.append(app.hub.arena.allocator(), .{ .id = space_id, .encrypted = false, .members = &.{ alice, bob } });
    }
    try app.hub.setState(space_id, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try app.hub.setState(space_id, "m.room.name", "", alice, "{\"name\":\"Garden\"}");
    try app.hub.setState(space_id, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try app.hub.setState(space_id, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"]}");
    try app.hub.setState(space_id, Inbox.Moderation.role_event, "", alice, "{\"30\":{\"name\":\"Ranger\",\"color\":\"#2e9e6b\",\"icon\":{\"key\":\"zatrix:shield\"}}}");

    const moderation = &app.state.workspace.moderation;
    manage(&app, room, .roles);
    // The Space-wide role appears automatically in its child room with its Space origin badge and icon.
    try app.waitText("30 · Ranger");
    try expect(app.tester.hasText("From Garden"));
    {
        const inherited = moderation.state().?.role(30).?;
        try expectEqualStrings("Ranger", inherited.name.?);
        try expectEqual(0x2e9e6b, inherited.color.?);
        try expectEqual(.shield, inherited.icon.?);
        try expectEqualStrings("Garden", inherited.from_space.?);
        try expect(!inherited.is_own);
    }

    // Overriding the inherited role in the child room writes a room-level tag with a chosen icon.
    moderation.role_edit = .{ .level = 30, .color = 0x2e9e6b, .icon = .shield };
    moderation.role_name.set("Warden");
    app.frame();
    try app.click("Crown");
    try app.click("Save role");
    try app.waitText("30 · Warden");
    try app.waitGone("Save role");
    try expectEqualStrings("{\"30\":{\"name\":\"Warden\",\"color\":\"#2e9e6b\",\"icon\":{\"key\":\"zatrix:crown\"}}}", try lastBody(&app.hub, role_path));
    {
        const overridden = moderation.state().?.role(30).?;
        try expect(overridden.is_own and overridden.has_space_default and overridden.from_space == null);
        try expectEqual(.crown, overridden.icon.?);
    }

    // Clearing the Zatrix icon removes the icon field cleanly.
    moderation.role_edit = .{ .level = 30, .color = 0x2e9e6b, .icon = .crown };
    moderation.role_name.set("Warden");
    app.frame();
    try app.click("No icon");
    try app.click("Save role");
    try app.waitGone("Save role");
    try expectEqualStrings("{\"30\":{\"name\":\"Warden\",\"color\":\"#2e9e6b\"}}", try lastBody(&app.hub, role_path));
    for (0..4000) |_| {
        app.frame();
        if (moderation.state().?.role(30).?.icon == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try expectEqual(@as(?Inbox.Moderation.RoleIcon, null), moderation.state().?.role(30).?.icon);

    // "Use Space role" removes the room override and restores the inherited Space role.
    moderation.role_edit = .{ .level = 30, .color = 0x2e9e6b, .icon = null };
    moderation.role_name.set("Warden");
    app.frame();
    try app.click("Use Space role");
    try app.waitText("30 · Ranger");
    try expect(app.tester.hasText("From Garden"));
    try expectEqual(.shield, moderation.state().?.role(30).?.icon.?);
}

test "Space role inheritance is deterministic, ignores malformed links, preserves future icons, and cannot revive deleted secondary roles" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, admin);
    // Preserves unknown future Zatrix icon keys when editing unrelated role fields.
    try party.hub.setState(room, Inbox.Moderation.role_event, "", bob, "{\"25\":{\"name\":\"Future\",\"icon\":{\"key\":\"zatrix:future\"}}}");
    try party.expect(.{ .describe_role = .{ .room_id = room, .level = 25, .name = "Still Future" } }, null);
    try expectEqualStrings("{\"25\":{\"name\":\"Still Future\",\"icon\":{\"key\":\"zatrix:future\"}}}", try lastBody(&party.hub, role_path));

    // Delete room role 25 while Bob still has level 50 and stale secondary [25] in member_event.
    try party.expect(.{ .forget_role = .{ .room_id = room, .level = 25 } }, null);
    try party.hub.setState(room, "m.room.power_levels", "", alice, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":50}}");
    try party.hub.setState(room, Inbox.Moderation.member_event, "bob:matrix.test", alice, "{\"levels\":[25]}");

    // Add three joined Spaces: malformed link, !z-space inserted first, and !a-space inserted second.
    const bad_space = "!bad:matrix.test";
    const z_space = "!z-space:matrix.test";
    const a_space = "!a-space:matrix.test";
    {
        party.hub.mutex.lockUncancelable(io);
        defer party.hub.mutex.unlock(io);
        const a = party.hub.arena.allocator();
        for ([_]Text{ bad_space, z_space, a_space }) |sid| {
            try party.hub.rooms.append(a, .{ .id = sid, .encrypted = false, .members = &.{alice} });
        }
    }
    for ([_]struct { Text, Text }{
        .{ bad_space, "Bad" },
        .{ z_space, "Zeta" },
        .{ a_space, "Alpha" },
    }) |entry| {
        try party.hub.setState(entry[0], "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
        try party.hub.setState(entry[0], "m.room.name", "", alice, try std.fmt.allocPrint(party.hub.arena.allocator(), "{{\"name\":\"{s}\"}}", .{entry[1]}));
        try party.hub.setState(entry[0], "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    }
    // Malformed m.space.child (non-string and invalid server name) must be ignored.
    try party.hub.setState(bad_space, "m.space.child", room, alice, "{\"via\":[123,\"bad host\"]}");
    try party.hub.setState(bad_space, Inbox.Moderation.role_event, "", alice, "{\"40\":{\"name\":\"Bogus\"}}");
    // Valid links from both Zeta (inserted first) and Alpha (inserted second).
    try party.hub.setState(z_space, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"]}");
    try party.hub.setState(z_space, Inbox.Moderation.role_event, "", alice, "{\"25\":{\"name\":\"ZetaRole\",\"color\":\"#ff0000\"}}");
    try party.hub.setState(a_space, "m.space.child", room, alice, "{\"via\":[\"matrix.test\"]}");
    try party.hub.setState(a_space, Inbox.Moderation.role_event, "", alice, "{\"25\":{\"name\":\"AlphaRole\",\"color\":\"#00ff00\"}}");
    // Wait until all three Spaces (including their links and role events) and the room member event have synced.
    for (0..60_000) |_| {
        _ = party.worker.poll(io, party.root, &party.session, party.keyring.store(), false);
        if (party.worker.client) |*client| {
            client.store_mutex.lockUncancelable(io);
            const ready = blk: {
                const child = client.store.rooms.getPtr(room) orelse break :blk false;
                if (child.stateEvent(Inbox.Moderation.member_event, "bob:matrix.test") == null) break :blk false;
                for ([_]Text{ bad_space, z_space, a_space }) |sid| {
                    const parent_space = client.store.rooms.getPtr(sid) orelse break :blk false;
                    if (parent_space.stateEvent("m.room.name", "") == null) break :blk false;
                    if (parent_space.stateEvent("m.space.child", room) == null) break :blk false;
                    if (parent_space.stateEvent(Inbox.Moderation.role_event, "") == null) break :blk false;
                }
                break :blk true;
            };
            client.store_mutex.unlock(io);
            if (ready) break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;

    // Deterministic order: !a-space beats !z-space regardless of insertion order, and malformed !bad is ignored.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    {
        const client = &party.worker.client.?;
        client.store_mutex.lockUncancelable(io);
        defer client.store_mutex.unlock(io);
        const snap = (try Inbox.Moderation.snapshot(arena.allocator(), &client.store, alice, .{ .room_id = room })).?;
        try expect(snap.role(40) == null);
        try expectEqualStrings("AlphaRole", snap.role(25).?.name.?);
        try expectEqualStrings("Alpha", snap.role(25).?.from_space.?);
    }

    // Demoting Bob from 50 must drop him to 0, NEVER reviving deleted room role 25 from a Space.
    try party.expect(.{ .set_role = .{ .room_id = room, .user_id = bob, .level = 50, .on = false } }, null);
    try expectEqualStrings("{\"users\":{\"" ++ alice ++ "\":100}}", try lastBody(&party.hub, put_state ++ "m.room.power_levels"));

    // Marking !z-space as canonical m.space.parent promotes it ahead of !a-space.
    try party.hub.setState(room, "m.space.parent", z_space, alice, "{\"via\":[\"matrix.test\"],\"canonical\":true}");
    for (0..60_000) |_| {
        _ = party.worker.poll(io, party.root, &party.session, party.keyring.store(), false);
        if (party.worker.client) |*client| {
            client.store_mutex.lockUncancelable(io);
            const has_parent = if (client.store.rooms.getPtr(room)) |r| r.stateEvent("m.space.parent", z_space) != null else false;
            client.store_mutex.unlock(io);
            if (has_parent) break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    {
        const client = &party.worker.client.?;
        client.store_mutex.lockUncancelable(io);
        defer client.store_mutex.unlock(io);
        const canonical_snap = (try Inbox.Moderation.snapshot(arena.allocator(), &client.store, alice, .{ .room_id = room })).?;
        try expectEqualStrings("ZetaRole", canonical_snap.role(25).?.name.?);
        try expectEqualStrings("Zeta", canonical_snap.role(25).?.from_space.?);
    }
}
