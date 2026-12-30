//! The icon in the system tray: it shows or hides the window, quits, and tells how much is unread.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const EncryptionSetup = @import("EncryptionSetup.zig");

/// All that leaves the app: no text, no room and no sender.
pub const Counts = struct {
    unread: u64 = 0,
    mentions: u64 = 0,

    /// The server chooses the numbers, so they can be too large to add.
    pub fn add(self: *Counts, unread: u64, mentions: u64) void {
        self.unread +|= unread;
        self.mentions +|= mentions;
    }

    pub fn tooltip(self: Counts, buf: *[96]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        self.write(&w) catch unreachable; // The longest numbers fit.
        return w.buffered();
    }

    fn write(self: Counts, w: *std.Io.Writer) !void {
        try w.writeAll("Zatrix");
        if (self.unread > 0) try w.print(" — {d} unread", .{self.unread});
        if (self.mentions > 0) try w.print("{s}{d} mention{s}", .{ if (self.unread > 0) ", " else " — ", self.mentions, if (self.mentions == 1) "" else "s" });
    }
};

fn awake(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

const win32 = struct {
    extern "user32" fn IsIconic(*anyopaque) callconv(.winapi) i32;
    extern "user32" fn ShowWindow(*anyopaque, i32) callconv(.winapi) i32;

    /// A minimized window counts as visible there, and the focus alone leaves it minimized.
    fn restore(hwnd: *anyopaque) void {
        const sw_restore = 9;
        if (IsIconic(hwnd) != 0) _ = ShowWindow(hwnd, sw_restore);
    }
};

/// `App` and `Icon` are those of NanoUI. Tests have their own, which reach no system tray.
/// It must not move once `start` ran.
pub fn Tray(comptime App: type, comptime Icon: type) type {
    return struct {
        const Self = @This();

        app: *App,
        io: std.Io,
        setup: *const EncryptionSetup,
        /// In milliseconds. Tests put another one here.
        now: *const fn (std.Io) i64 = awake,
        icon: ?*Icon = null,
        counts: Counts = .{},
        ticking: bool = false,
        /// The last frame wants the next beat of the display.
        needs_beat: bool = true,
        active: bool = true,
        /// When the window stopped being the active one.
        left: ?i64 = null,

        /// Without a tray, the app goes on as if there were none.
        pub fn start(self: *Self) void {
            const icon = self.app.newTray(.{
                .tooltip = "Zatrix",
                .menu = &.{
                    .{ .label = "Show / Hide Zatrix", .click = .of(self, showOrHide) },
                    .separator,
                    .{ .label = "Quit", .click = .of(self, quit) },
                },
                // On macOS a click opens the menu, and would do both.
                .on_click = if (builtin.os.tag == .macos) null else .{ .ctx = self, .func = clicked },
            }) catch return;
            icon.setImage(&mark, mark_side, mark_side, 2, false);
            self.icon = icon;
        }

        /// Call before the app is destroyed.
        pub fn stop(self: *Self) void {
            const icon = self.icon orelse return;
            self.icon = null;
            // On macOS the app does not notice, and would destroy it again.
            for (self.app.trays.items, 0..) |item, i| if (item == icon) {
                _ = self.app.trays.orderedRemove(i);
                break;
            };
            icon.destroy();
        }

        /// Call after each frame.
        pub fn update(self: *Self, counts: Counts, active: bool) void {
            if (self.active and !active) self.left = self.now(self.io);
            self.active = active;
            const icon = self.icon orelse return;
            if (std.meta.eql(counts, self.counts)) return;
            self.counts = counts;
            var buf: [96]u8 = undefined;
            icon.setTooltip(counts.tooltip(&buf));
        }

        /// Null once the window was closed, where the app can outlive it.
        fn window(self: *Self) ?@TypeOf(self.app.windows.items[0]) {
            return if (self.app.windows.items.len > 0) self.app.windows.items[0] else null;
        }

        pub fn isHidden(self: *Self) bool {
            const w = self.window() orelse return true;
            return !w.isVisible();
        }

        fn show(self: *Self) void {
            const w = self.window() orelse return;
            if (!w.isVisible()) w.show();
            if (builtin.os.tag == .windows and @hasField(@TypeOf(w.*), "hwnd")) if (w.hwnd) |hwnd| win32.restore(hwnd);
            w.focus();
        }

        /// Shows the window for something new from outside, and draws it.
        pub fn raise(self: *Self) void {
            self.show();
            self.redraw();
        }

        pub fn redraw(self: *Self) void {
            if (self.window()) |w| w.redraw();
        }

        fn hide(self: *Self) void {
            const w = self.window() orelse return;
            w.hide();
            self.needs_beat = true;
            self.tick();
        }

        /// A hidden window that waits for the next beat of the display gets none, but its frames
        /// are what takes new messages from the worker. All else that asks for a frame gets it there too.
        fn tick(self: *Self) void {
            if (self.ticking) return;
            self.ticking = true;
            App.after(1000, self, struct {
                fn call(ctx: ?*anyopaque) callconv(.c) void {
                    const tray: *Self = @ptrCast(@alignCast(ctx.?));
                    tray.ticking = false;
                    const w = tray.window() orelse return;
                    if (w.isVisible()) return;
                    if (tray.needs_beat) w.redraw();
                    tray.tick();
                }
            }.call);
        }

        fn clicked(ctx: *anyopaque, _: *Icon) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const w = self.window() orelse return;
            // The click can take the focus before it arrives here, as on Windows.
            const just_left = if (self.left) |left| self.now(self.io) - left < 500 else false;
            if (w.isVisible() and (w.isFocused() or just_left)) self.hide() else self.show();
        }

        /// The open menu can have the focus, so this only asks whether the window is there.
        fn showOrHide(self: *Self, _: *nanoui.menu.Item) void {
            const w = self.window() orelse return;
            if (w.isVisible()) self.hide() else self.show();
        }

        /// Like closing the window, but not while a new recovery key would be lost: that is on show.
        fn quit(self: *Self, _: *nanoui.menu.Item) void {
            if (self.setup.blocksSignOut()) self.show() else self.app.quit();
        }
    };
}

const mark_side = 32;
/// A white Z on a dark square, as premultiplied BGRA.
const mark: [mark_side * mark_side * 4]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var pixels: [mark_side * mark_side * 4]u8 = undefined;
    for (0..mark_side) |y| for (0..mark_side) |x| {
        const corner = @as(u8, @min(x, mark_side - 1 - x)) + @min(y, mark_side - 1 - y) < 4;
        const bar = x >= 8 and x < 24 and ((y >= 7 and y < 11) or (y >= 21 and y < 25));
        const stroke = y >= 11 and y < 21 and x + y >= 29 and x + y < 35;
        const color: [4]u8 = if (corner) @splat(0) else if (bar or stroke) @splat(255) else .{ 0x20, 0x1a, 0x18, 255 };
        pixels[(y * mark_side + x) * 4 ..][0..4].* = color;
    };
    break :blk pixels;
};

test "the tooltip has numbers only" {
    var buf: [96]u8 = undefined;
    for ([_]struct { Counts, []const u8 }{
        .{ .{}, "Zatrix" },
        .{ .{ .unread = 3 }, "Zatrix — 3 unread" },
        .{ .{ .mentions = 1 }, "Zatrix — 1 mention" },
        .{ .{ .unread = 12, .mentions = 2 }, "Zatrix — 12 unread, 2 mentions" },
    }) |case| try std.testing.expectEqualStrings(case[1], case[0].tooltip(&buf));
    var counts: Counts = .{};
    for (0..2) |_| counts.add(1 << 63, 1 << 63);
    try std.testing.expectEqual(Counts{ .unread = std.math.maxInt(u64), .mentions = std.math.maxInt(u64) }, counts);
    _ = counts.tooltip(&buf);
}

const Fake = struct {
    const Window = struct {
        visible: bool = true,
        focused: bool = true,
        redraws: usize = 0,

        fn isVisible(self: *Window) bool {
            return self.visible;
        }
        fn isFocused(self: *Window) bool {
            return self.focused;
        }
        fn show(self: *Window) void {
            self.visible = true;
        }
        fn focus(self: *Window) void {
            self.focused = true;
        }
        fn hide(self: *Window) void {
            self.* = .{ .visible = false, .focused = false, .redraws = self.redraws };
        }
        fn redraw(self: *Window) void {
            self.redraws += 1;
        }
    };
    const Icon = struct {
        tooltip: [96]u8 = undefined,
        tooltip_len: usize = 0,
        changes: usize = 0,
        destroyed: usize = 0,

        fn setImage(_: *Icon, bgra: []const u8, width: usize, height: usize, _: f64, _: bool) void {
            std.debug.assert(bgra.len == width * height * 4);
        }
        fn setTooltip(self: *Icon, text: []const u8) void {
            @memcpy(self.tooltip[0..text.len], text);
            self.tooltip_len = text.len;
            self.changes += 1;
        }
        fn destroy(self: *Icon) void {
            self.destroyed += 1;
        }
    };
    const Options = struct {
        tooltip: []const u8,
        menu: []const nanoui.MenuItem,
        on_click: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, *Icon) void },
    };
    const Timer = struct { ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void };
    var timer: ?Timer = null;
    var time: i64 = 0;

    fn clock(_: std.Io) i64 {
        return time;
    }

    host: bool = true,
    icon: Icon = .{},
    trays: std.ArrayList(*Icon) = .empty,
    windows: std.ArrayList(*Window) = .empty,
    items: [2]nanoui.MenuClick = undefined,
    quits: usize = 0,

    fn newTray(self: *Fake, opts: Options) !*Icon {
        if (!self.host) return error.NoSessionBus;
        self.items = .{ opts.menu[0].click.?, opts.menu[2].click.? };
        try self.trays.append(std.testing.allocator, &self.icon);
        return &self.icon;
    }
    fn after(_: u64, ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        timer = .{ .ctx = ctx, .func = func };
    }
    fn fire() void {
        const due = timer orelse return;
        timer = null;
        due.func(due.ctx);
    }
    fn quit(self: *Fake) void {
        self.quits += 1;
    }
    fn choose(self: *Fake, item: usize) void {
        var unused: nanoui.menu.Item = undefined;
        self.items[item].func(self.items[item].ctx, &unused);
    }
    fn deinit(self: *Fake) void {
        self.trays.deinit(std.testing.allocator);
        self.windows.deinit(std.testing.allocator);
        timer = null;
    }
};

test "the tray shows and hides the window, counts, and goes before the app" {
    const t = std.testing;
    var window: Fake.Window = .{};
    var app: Fake = .{};
    defer app.deinit();
    try app.windows.append(t.allocator, &window);
    var setup: EncryptionSetup = .{};
    var tray: Tray(Fake, Fake.Icon) = .{ .app = &app, .io = std.testing.io, .setup = &setup, .now = Fake.clock };
    tray.start();
    const T = @TypeOf(tray);

    // The icon hides the window that is in use, brings back a hidden one and raises a covered one.
    T.clicked(&tray, &app.icon);
    try t.expect(!window.visible);
    T.clicked(&tray, &app.icon);
    try t.expect(window.visible and window.focused);
    window.focused = false;
    T.clicked(&tray, &app.icon);
    try t.expect(window.visible and window.focused);

    // A click that takes the focus first hides the window too, unless it was left before.
    for ([_]i64{ 100, 5000 }) |passed| {
        tray.update(.{}, true);
        window.focused = false;
        tray.update(.{}, false);
        Fake.time += passed;
        T.clicked(&tray, &app.icon);
        try t.expectEqual(passed == 5000, window.visible);
        try t.expectEqual(!window.visible, tray.isHidden());
        if (!window.visible) T.clicked(&tray, &app.icon);
        try t.expect(window.visible and window.focused);
    }

    // The menu has the focus itself, and hides a visible window all the same.
    window.focused = false;
    app.choose(0);
    try t.expect(!window.visible);
    // Frames go on while it is hidden, and only then.
    Fake.fire();
    Fake.fire();
    try t.expectEqual(2, window.redraws);
    app.choose(0);
    try t.expect(window.visible and window.focused);
    Fake.fire();
    try t.expect(Fake.timer == null);
    try t.expectEqual(2, window.redraws);

    for (0..2) |_| tray.update(.{ .unread = 3 }, true);
    try t.expectEqual(1, app.icon.changes);
    try t.expectEqualStrings("Zatrix — 3 unread", app.icon.tooltip[0..app.icon.tooltip_len]);
    tray.update(.{}, true);
    try t.expectEqualStrings("Zatrix", app.icon.tooltip[0..app.icon.tooltip_len]);

    window.hide();
    setup.running = .{ .id = 0, .op = .enable_backup };
    app.choose(1);
    try t.expect(app.quits == 0 and window.visible);
    setup.running = null;
    app.choose(1);
    try t.expectEqual(1, app.quits);

    // A window that was closed is not used any more.
    app.windows.clearRetainingCapacity();
    app.choose(0);
    T.clicked(&tray, &app.icon);

    for (0..2) |_| tray.stop();
    try t.expectEqual(1, app.icon.destroyed);
    try t.expectEqual(0, app.trays.items.len);
    tray.update(.{ .unread = 1 }, true);
    try t.expectEqualStrings("Zatrix", app.icon.tooltip[0..app.icon.tooltip_len]);
}

test "without a tray the app goes on" {
    var app: Fake = .{ .host = false };
    defer app.deinit();
    var setup: EncryptionSetup = .{};
    var tray: Tray(Fake, Fake.Icon) = .{ .app = &app, .io = std.testing.io, .setup = &setup, .now = Fake.clock };
    tray.start();
    tray.update(.{ .unread = 1 }, true);
    tray.stop();
    try std.testing.expect(tray.icon == null and app.icon.changes == 0 and app.icon.destroyed == 0);
}
