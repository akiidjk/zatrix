//! What wakes the window: finished work does, and nothing polls for it.
const std = @import("std");
const ui = @import("nanoui").ui;
const Accounts = @import("Accounts.zig");
const accounts_test = @import("multi_account_test.zig");
const App = accounts_test.App;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Text = []const u8;

const alices = "!alices:matrix.test";
const bobs = "!bobs:matrix.test";
const carol = "@carol:matrix.test";

/// In place of the main loop of the system.
const Main = struct {
    var func: ?*const fn (?*anyopaque) callconv(.c) void = null;
    var calls: std.atomic.Value(usize) = .init(0);
    var posted: std.Io.Event = .unset;
    var refuses: bool = false;

    fn reset() void {
        refuses = false;
        func = null;
        calls.store(0, .monotonic);
        posted.reset();
    }

    fn post(_: ?*anyopaque, wanted: *const fn (?*anyopaque) callconv(.c) void) bool {
        if (refuses) return false;
        // `Accounts` has one call on its way at most.
        func = wanted;
        _ = calls.fetchAdd(1, .monotonic);
        posted.set(io);
        return true;
    }

    /// Sleeps until a call comes. False if none did.
    fn run(accounts: *Accounts, max_ms: i64) bool {
        posted.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(max_ms), .clock = .awake } }) catch return false;
        posted.reset();
        func.?(accounts);
        return true;
    }
};

/// As a window does after a frame: sleeps until a wake or until the view wants the next one.
fn sleep(app: *App) void {
    const t = &app.tester;
    const wait_s: f64 = if (t.ctx.animating) 0.016 else @min(t.ctx.frame_in_hidden orelse 60, 60);
    const began = std.Io.Timestamp.now(io, .awake);
    _ = Main.run(&app.accounts, @intFromFloat(@max(1, wait_s * 1000)));
    t.time += @as(f64, @floatFromInt(began.untilNow(io, .awake).toMilliseconds())) / 1000;
}

/// Both accounts signed in, each in a long poll that the server holds.
fn begin(app: *App) !void {
    Main.reset();
    accounts_test.on_main = Main.post;
    defer accounts_test.on_main = null;
    try app.startBoth();
    errdefer app.deinit();
    app.hub.hold_target = "/sync";
    app.hub.hold_request.store(true, .release);
    try until(app, isQuiet);
}

/// Every account only waits for the server, and all that was read for the room on the screen is drawn.
fn isQuiet(app: *App) bool {
    if (app.tester.ctx.animating or app.tester.ctx.frame_in_hidden orelse 60 < 1) return false;
    for (app.accounts.slots.items) |state| if (!state.workspace.worker.isSyncWaiting() or state.workspace.worker.done.load(.acquire)) return false;
    const reader = &app.accounts.current().workspace.reader;
    return reader.job == null and !reader.dirty;
}

fn until(app: *App, isDone: *const fn (*App) bool) !void {
    const began = std.Io.Timestamp.now(io, .awake);
    while (began.untilNow(io, .awake).toSeconds() < 25) {
        app.tester.frame();
        // Before the sleep, as nothing wakes an app that has just become quiet.
        if (isDone(app)) return;
        sleep(app);
    }
    return error.Timeout;
}

var alice_syncs: u64 = 0;

test "a finished sync wakes the window for the account on the screen and for a hidden one, and nothing polls" {
    var app: App = undefined;
    try begin(&app);
    defer app.deinit();
    // The long polls of both are open, which is no reason to draw.
    app.tester.frame();
    try expect(app.tester.ctx.frame_in_hidden.? >= 10);

    const Case = struct { Text, *const fn (*App) bool };
    for ([_]Case{
        .{ bobs, struct {
            fn call(a: *App) bool {
                return a.tester.hasText("wake up");
            }
        }.call },
        .{ alices, struct {
            fn call(a: *App) bool {
                return a.slot("@alice:matrix.test").workspace.worker.syncs > alice_syncs;
            }
        }.call },
    }) |case| {
        alice_syncs = app.slot("@alice:matrix.test").workspace.worker.syncs;
        try app.hub.receiveMessage(case[0], carol, "{\"msgtype\":\"m.text\",\"body\":\"wake up\"}");
        const began = std.Io.Timestamp.now(io, .awake);
        app.hub.hold_request.store(false, .release);
        try until(&app, case[1]);
        // Far below the time that the window sleeps by itself, also on a busy machine.
        try expect(began.untilNow(io, .awake).toSeconds() < 8);
        app.hub.hold_request.store(true, .release);
        try until(&app, isQuiet);
    }
}

test "no wake is lost, and many make one call" {
    var accounts: Accounts = .{ .io = io, .on_main = Main.post };
    accounts.is_closed = true; // There is no account to draw.
    Main.reset();
    for (0..3) |_| Accounts.wake(&accounts);
    try expectEqual(1, Main.calls.load(.monotonic));
    try expect(Main.run(&accounts, 0));
    Accounts.wake(&accounts);
    try expectEqual(2, Main.calls.load(.monotonic));
    try expect(Main.run(&accounts, 0));
    // One that the system refuses does not block those after it.
    Main.refuses = true;
    Accounts.wake(&accounts);
    Main.refuses = false;
    Accounts.wake(&accounts);
    try expect(Main.run(&accounts, 0));

    const count = 20_000;
    const Job = struct {
        fn run(done: *std.atomic.Value(usize), to: *Accounts) void {
            for (1..count + 1) |i| {
                done.store(i, .release);
                Accounts.wake(to);
            }
        }
    };
    var done: [4]std.atomic.Value(usize) = @splat(.init(0));
    var threads: [4]std.Thread = undefined;
    for (&threads, &done) |*thread, *value| thread.* = try std.Thread.spawn(.{}, Job.run, .{ value, &accounts });
    // It only ever sleeps until the next call, so a lost one leaves it here.
    var is_lost = false;
    var seen: usize = 0;
    while (seen < threads.len and !is_lost) {
        is_lost = !Main.run(&accounts, 20_000);
        seen = 0;
        for (&done) |*value| seen += @intFromBool(value.load(.acquire) == count);
    }
    for (threads) |thread| thread.join();
    try expect(!is_lost);
}

test "a wake that comes after the accounts are gone does nothing" {
    var app: App = undefined;
    try begin(&app);
    // Closing cancels the long polls, whose ends wake.
    app.deinit();
    try expect(Main.run(&app.accounts, 0));
}

test "a session is checked at once also without a cache" {
    var worker: @import("Inbox.zig").Worker = .{ .storage_failed = true, .verified = false };
    try expect(worker.nextPoll().? < 0.1);
    worker.verified = true;
    try expectEqual(null, worker.nextPoll());
}

test "what waits for the time asks for its own frame" {
    var app: App = undefined;
    try begin(&app);
    defer app.deinit();
    const workspace = &app.accounts.current().workspace;
    // The others see for four seconds that the user types.
    workspace.draftFor(workspace.selected.?).?.set("hello");
    try until(&app, isTyping);
    try until(&app, isQuiet);
    try expect(app.tester.ctx.frame_in_hidden.? <= 4.1);
    try until(&app, struct {
        fn call(a: *App) bool {
            return !isTyping(a);
        }
    }.call);

    // A request from the view starts at once, although nothing but the long poll runs.
    try until(&app, isQuiet);
    _ = workspace.worker.submit(.{ .get_presence = .{ .user_id = carol } }).?;
    try expect(workspace.worker.nextPoll().? < 0.1);
}

fn isTyping(app: *App) bool {
    return app.accounts.current().workspace.typing_sent_active;
}
