//! The roles of a Space in its rooms, against a loopback homeserver.
const std = @import("std");
const Inbox = @import("Inbox.zig");
const Moderation = Inbox.Moderation;
const moderation_test = @import("moderation_test.zig");
const App = moderation_test.App;
const Party = moderation_test.Party;
const lastBody = moderation_test.lastBody;
const TestHomeserver = @import("client/TestHomeserver.zig");
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const carol = "@carol:matrix.test";
const room = "!room:matrix.test";
const other = "!other:matrix.test";
const space = "!space:matrix.test";
const put_room = "PUT /_matrix/client/v3/rooms/%21room%3Amatrix.test/state/";
const put_other = "PUT /_matrix/client/v3/rooms/%21other%3Amatrix.test/state/";
const put_space = "PUT /_matrix/client/v3/rooms/%21space%3Amatrix.test/state/";
const power = "m.room.power_levels";
const admin = "{\"users\":{\"" ++ alice ++ "\":100}}";
const helper = "{\"25\":{\"name\":\"Helper\"}}";
const followed = "{\"space_id\":\"" ++ space ++ "\"}";

/// A Space of alice that lists both rooms, which are hers too.
fn addSpace(hub: *TestHomeserver, levels: Text) !void {
    {
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        try hub.rooms.append(hub.arena.allocator(), .{ .id = space, .encrypted = false, .members = &.{alice} });
    }
    try hub.setState(space, "m.room.create", "", alice, "{\"room_version\":\"11\",\"type\":\"m.space\"}");
    try hub.setState(space, "m.room.member", alice, alice, "{\"membership\":\"join\"}");
    try hub.setState(space, "m.room.member", bob, bob, "{\"membership\":\"join\",\"displayname\":\"Robert\"}");
    try hub.setState(space, power, "", alice, levels);
    try hub.setState(space, "m.room.name", "", alice, "{\"name\":\"Garden\"}");
    try hub.setState(space, Moderation.role_event, "", alice, helper);
    try hub.setState(other, "m.room.create", "", alice, "{\"room_version\":\"11\"}");
    try hub.setState(other, power, "", alice, admin);
    for ([_]Text{ room, other }) |id| try hub.setState(space, "m.space.child", id, alice, "{\"via\":[\"matrix.test\"]}");
}

fn waitUntil(app: *App, context: anytype, comptime done: fn (@TypeOf(context), *App) bool) !void {
    for (0..4000) |_| {
        app.frame();
        if (done(context, app)) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn waitCount(app: *App, path: Text, count: usize) !void {
    try waitUntil(app, .{ path, count }, struct {
        fn done(want: struct { Text, usize }, a: *App) bool {
            return a.hub.count(want[0]) >= want[1];
        }
    }.done);
    try expectEqual(count, app.hub.count(path));
}

fn openRoles(app: *App, id: Text) !void {
    app.state.workspace.side_panel_open = false;
    app.state.workspace.manage(id, .roles);
    try app.waitText("New role…");
}

fn startSpace(app: *App, room_levels: Text) !void {
    try app.start(alice, room_levels);
    errdefer app.deinit();
    try addSpace(&app.hub, admin);
    try waitUntil(app, {}, struct {
        fn done(_: void, a: *App) bool {
            for (a.state.workspace.worker.rooms.spaces) |found| if (std.mem.eql(u8, found.title, "Garden") and found.children.len == 2) return true;
            return false;
        }
    }.done);
}

test "a room takes over the roles of a Space, and nobody loses anything there" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ carol ++ "\":75},\"org.example\":1}");
    try party.hub.setState(room, Moderation.role_event, "", alice, "{\"25\":{\"name\":\"Old\"},\"5\":{\"name\":\"Five\"}}");
    try addSpace(&party.hub, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":50,\"" ++ carol ++ "\":25,\"@dora:matrix.test\":-1}}");
    try party.hub.setState(space, Moderation.member_event, bob[1..], alice, "{\"levels\":[25]}");
    try party.synced(alice);
    const request: Inbox.Action.Request = .{ .follow_space_roles = .{ .space_id = space, .room_id = room, .on = true } };

    // Of a change that the server stops, the rights are the last part.
    party.hub.fault = .{ .match = put_room ++ power, .status = "502 Bad Gateway" };
    try party.expect(request, .server);
    try expectEqual(0, party.hub.count(put_room ++ Moderation.follow_event));
    try party.expect(request, null);
    try expectEqualStrings("{\"25\":{\"name\":\"Helper\"},\"5\":{\"name\":\"Five\"}}", try lastBody(&party.hub, put_room ++ Moderation.role_event));
    try expectEqualStrings("{\"users\":{\"" ++ alice ++ "\":100,\"" ++ carol ++ "\":75,\"" ++ bob ++ "\":50,\"@dora:matrix.test\":-1},\"org.example\":1}", try lastBody(&party.hub, put_room ++ power));
    try expectEqualStrings("{\"levels\":[25]}", try lastBody(&party.hub, put_room ++ Moderation.member_event ++ "/bob%3Amatrix.test"));
    // The higher level of carol stays, and the role of the Space is noted beside it.
    try expectEqualStrings("{\"levels\":[25]}", try lastBody(&party.hub, put_room ++ Moderation.member_event ++ "/carol%3Amatrix.test"));
    try expectEqualStrings(followed, try lastBody(&party.hub, put_room ++ Moderation.follow_event));
}

test "a room keeps all as it is if the account may not give everyone their role" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, "{\"users\":{\"" ++ alice ++ "\":60}}");
    try addSpace(&party.hub, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":75,\"" ++ carol ++ "\":25}}");
    try party.synced(alice);
    try party.expect(.{ .follow_space_roles = .{ .space_id = space, .room_id = room, .on = true } }, .forbidden);
    // A room is no Space.
    try party.expect(.{ .follow_space_roles = .{ .space_id = other, .room_id = room, .on = true } }, .invalid_request);
    try expectEqual(0, party.hub.count("PUT "));
}

test "a role that is less than everyone has in a room takes nothing away there" {
    var party: Party = undefined;
    try party.start();
    defer party.deinit();
    try moderation_test.govern(&party.hub, alice, "{\"users\":{\"" ++ alice ++ "\":100},\"users_default\":50}");
    try addSpace(&party.hub, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":25}}");
    try party.synced(alice);
    try party.expect(.{ .follow_space_roles = .{ .space_id = space, .room_id = room, .on = true } }, null);
    try party.expect(.{ .set_role = .{ .room_id = room, .user_id = bob, .level = 25, .from_space = .{ .default_level = 0 } } }, null);
    try expectEqual(0, party.hub.count(put_room ++ power));
}

test "rooms take over the roles after a question, and then get every change of them" {
    var app: App = undefined;
    try startSpace(&app, admin);
    defer app.deinit();
    const moderation = &app.state.workspace.moderation;
    try openRoles(&app, space);
    try app.waitText("Rooms with these roles");
    try app.waitLabel(room);
    try app.clickLabel(room);
    try app.waitText("Use the roles");
    try app.click("Cancel");
    try expectEqual(0, app.hub.count("PUT "));
    try app.clickLabel(room);
    try app.click("Use the roles");
    try waitCount(&app, put_room ++ Moderation.follow_event, 1);
    try waitUntil(&app, {}, struct {
        fn done(_: void, a: *App) bool {
            const found = a.state.workspace.moderation.state() orelse return false;
            for (found.space_rooms) |one| if (one.follows) return std.mem.eql(u8, one.room_id, room);
            return false;
        }
    }.done);

    // Given in the Space, also after its settings were closed.
    moderation.open(&app.tester.ctx, bob);
    try app.waitLabel("Add a role");
    try expect(app.tester.hasText("A change of roles counts in 1 room of this Space too."));
    try app.clickLabel("Add a role");
    try app.clickLabel("Helper");
    app.state.workspace.managed_id = null;
    app.frame();
    try waitCount(&app, put_room ++ power, 1);
    try expect(std.mem.find(u8, try lastBody(&app.hub, put_room ++ power), "\"" ++ bob ++ "\":25") != null);
    try waitUntil(&app, {}, struct {
        fn done(_: void, a: *App) bool {
            return a.state.workspace.moderation.cascade.running == null and a.state.workspace.moderation.cascade.waiting.items.len == 0;
        }
    }.done);
    try expectEqual(0, app.hub.count(put_other));

    // The room says where its roles come from.
    try openRoles(&app, room);
    try app.waitText("This room takes over the roles of the Space Garden. Change them there to change them everywhere.");
}

test "what a room refuses is told and retried in order, and a busy server is waited for" {
    var app: App = undefined;
    try startSpace(&app, admin);
    defer app.deinit();
    const moderation = &app.state.workspace.moderation;
    try app.hub.setState(room, Moderation.follow_event, "", alice, followed);
    try openRoles(&app, space);
    try app.waitText("Update the rooms");
    app.hub.fault = .{ .match = put_room, .status = "429 Too Many Requests", .body = "{\"errcode\":\"M_LIMIT_EXCEEDED\",\"error\":\"slow down\",\"retry_after_ms\":20}" };
    const change = struct {
        fn change(a: *App, name: Text) !void {
            const m = &a.state.workspace.moderation;
            m.role_edit = .{ .level = 25, .color = null };
            m.role_name.set(name);
            a.frame();
            try a.click("Save role");
            try a.waitGone("Save role");
        }
    }.change;
    try change(&app, "First");
    // One that was refused for now, and one that was taken.
    try waitCount(&app, put_room ++ Moderation.role_event, 2);
    try expectEqualStrings("{\"25\":{\"name\":\"First\"}}", try lastBody(&app.hub, put_room ++ Moderation.role_event));

    app.hub.fault = .{ .match = put_room, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    try change(&app, "Second");
    try app.waitText("These rooms do not have all changes of the roles:");
    try app.waitText(room ++ ": not allowed");
    // It must not overtake the one that failed.
    try change(&app, "Third");
    try waitUntil(&app, {}, struct {
        fn done(_: void, a: *App) bool {
            return a.state.workspace.moderation.cascade.failed.items.len == 2;
        }
    }.done);
    try expectEqual(3, app.hub.count(put_room ++ Moderation.role_event));
    try app.click("Retry");
    try app.waitGone("These rooms do not have all changes of the roles:");
    try waitCount(&app, put_room ++ Moderation.role_event, 5);
    try expectEqualStrings("{\"25\":{\"name\":\"Third\"}}", try lastBody(&app.hub, put_room ++ Moderation.role_event));

    // Without the change in the Space, no room changes.
    app.hub.fault = .{ .match = put_space, .status = "403 Forbidden", .body = "{\"errcode\":\"M_FORBIDDEN\",\"error\":\"synthetic\"}" };
    moderation.role_edit = .{ .level = 25, .color = null };
    moderation.role_name.set("Fourth");
    app.frame();
    try app.click("Save role");
    try app.waitText("Could not save the role: not allowed");
    try app.click("Dismiss");
    try expect(moderation.cascade.waiting.items.len == 0 and moderation.cascade.running == null);
    try expectEqual(5, app.hub.count(put_room ++ Moderation.role_event));
}

test "only someone who can change the levels of a room makes it take over roles" {
    var app: App = undefined;
    try startSpace(&app, "{\"users\":{\"" ++ alice ++ "\":100,\"" ++ bob ++ "\":50},\"events\":{\"m.room.power_levels\":100}}");
    defer app.deinit();
    // Bob may write the event, but not the levels that would come of it.
    try app.hub.setState(room, Moderation.follow_event, "", bob, followed);
    try app.hub.setState(other, Moderation.follow_event, "", alice, followed);
    try openRoles(&app, space);
    try waitUntil(&app, {}, struct {
        fn done(_: void, a: *App) bool {
            const found = a.state.workspace.moderation.state() orelse return false;
            var others = false;
            for (found.space_rooms) |one| if (std.mem.eql(u8, one.room_id, other)) {
                others = one.follows;
            };
            return others;
        }
    }.done);
    for (app.state.workspace.moderation.state().?.space_rooms) |one| try expectEqual(std.mem.eql(u8, one.room_id, other), one.follows);
}
