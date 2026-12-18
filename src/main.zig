const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("design.zig");
const Gallery = @import("Gallery.zig");

pub const panic = nanoui.panic;
pub const std_options = nanoui.std_options;

pub fn main(init: nanoui.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Zatrix" });
    defer app.destroy();
    var state: State = .{ .io = app.io };
    const args = if (nanoui.Init == std.process.Init) init.minimal.args else init.args;
    var iter = try args.iterateAllocator(gpa);
    defer iter.deinit();
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--components")) state.components = true;
    }
    defer state.deinit();
    _ = try app.newWindow(.{
        .title = "Zatrix",
        .width = 1040,
        .height = 720,
        .content = .{ .view = .init(&state, State.view) },
    });
    try app.run();
}

const matrix = @import("matrix");
const auth = matrix.auth;
const gpa = std.heap.c_allocator;

const Result = union(enum) {
    signed_in: auth.Session,
    signed_out,
    failure: []const u8,
};

const Request = union(enum) {
    login: struct { server: []const u8, user: []const u8, password: []u8 },
    logout: auth.Session,

    fn run(req: Request, io: std.Io, done: *std.atomic.Value(bool)) Result {
        defer done.store(true, .release);
        var client = matrix.HttpClient.init(gpa, io);
        defer client.deinit();
        switch (req) {
            .login => |fields| {
                defer {
                    std.crypto.secureZero(u8, fields.password);
                    gpa.free(fields.password);
                }
                return signIn(&client, io, fields.server, fields.user, fields.password) catch
                    .{ .failure = "Could not complete sign-in." };
            },
            .logout => |session| {
                const failed: Result = .{ .failure = "Sign-out failed. Try again." };
                var out = session.logout(&client, gpa, .{}) catch return failed;
                defer out.deinit();
                return if (out == .logged_out) .signed_out else failed;
            },
        }
    }

    fn signIn(client: *matrix.HttpClient, io: std.Io, server: []const u8, user: []const u8, password: []const u8) !Result {
        const deadline = matrix.HttpClient.default_timeout.toDeadline(io);
        const policy: auth.SchemePolicy = .allow_loopback_http;
        var flows = try auth.getLoginFlows(client, gpa, server, .{ .scheme_policy = policy, .timeout = deadline });
        defer flows.deinit(gpa);
        switch (flows) {
            .flows => |f| if (!f.supportsPassword()) return .{ .failure = "This server does not offer password login." },
            .failed => |err| return switch (err) {
                .invalid_base_url, .insecure_base_url => .{ .failure = "Enter a valid HTTPS homeserver URL." },
                else => .{ .failure = "Could not load sign-in methods." },
            },
        }
        var result = try auth.login(client, gpa, server, .{
            .credentials = .{ .password = .{ .identifier = .{ .user = user }, .password = password } },
            .initial_device_display_name = "Zatrix",
        }, .{ .scheme_policy = policy, .timeout = deadline });
        defer result.deinit(gpa);
        return switch (result) {
            .authenticated => |session| .{ .signed_in = try auth.Session.fromLogin(gpa, server, policy, session) },
            .failed => |err| .{ .failure = if (err == .matrix_error and err.matrix_error.value.status == 403)
                "Sign-in rejected. Check your credentials."
            else
                "Sign-in failed. Try again." },
        };
    }
};

pub const State = struct {
    io: std.Io,
    gallery: Gallery = .{},
    components: bool = false,
    details: bool = false,
    server: ui.TextBuffer = .{},
    user: ui.TextBuffer = .{},
    password: ui.TextBuffer = .{},
    message: ?[]const u8 = null,
    session: ?auth.Session = null,
    pending: ?std.Io.Future(Result) = null,
    done: std.atomic.Value(bool) = .init(false),

    fn clearPassword(self: *State) void {
        std.crypto.secureZero(u8, self.password.buf.allocatedSlice());
        self.password.set("");
    }

    pub fn deinit(self: *State) void {
        if (self.pending) |*job| self.finish(job.cancel(self.io));
        if (self.session) |*s| s.deinit(gpa);
        self.clearPassword();
        self.password.deinit();
        self.gallery.query.deinit();
        self.server.deinit();
        self.user.deinit();
    }

    fn finish(self: *State, result: Result) void {
        self.pending = null;
        switch (result) {
            .signed_in => |s| self.session = s,
            .signed_out => {
                self.session.?.deinit(gpa);
                self.session = null;
            },
            .failure => |message| self.message = message,
        }
    }

    fn submit(self: *State) void {
        const server = std.mem.trim(u8, self.server.text(), " \t\r\n");
        const user = std.mem.trim(u8, self.user.text(), " \t\r\n");
        const password = self.password.text();
        if (server.len == 0 or user.len == 0 or password.len == 0) {
            self.message = "Enter your homeserver, username and password.";
            return;
        }
        if (server.len > 2048 or user.len > 255 or password.len > 4096) {
            self.message = "One of the fields is too long.";
            return;
        }
        const secret = gpa.dupe(u8, password) catch {
            self.message = "Not enough memory to sign in.";
            return;
        };
        self.clearPassword();
        self.start(.{ .login = .{ .server = server, .user = user, .password = secret } });
    }

    // The form stays hidden and its buffers remain alive until the job joins.
    fn start(self: *State, req: Request) void {
        self.message = null;
        self.done.store(false, .monotonic);
        self.pending = self.io.concurrent(Request.run, .{ req, self.io, &self.done }) catch {
            if (req == .login) {
                std.crypto.secureZero(u8, req.login.password);
                gpa.free(req.login.password);
            }
            self.message = "Cannot start a background task.";
            return;
        };
    }

    pub fn view(self: *State, c: *ui.Context) void {
        const system = design.presets[self.gallery.preset];
        system.apply(c);
        const root = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer root.end();
        {
            const bar = ui.div(c).row().wFull().itemsCenter().justifyBetween().px(if (c.size.w < 600) 14 else 28).py(15);
            defer bar.end();
            design.brand(c);
            if (self.pending == null and design.link(c, if (self.components) "Back" else "UI components")) {
                self.components = !self.components;
                self.clearPassword();
            }
        }
        ui.divider(c);
        if (self.components) return self.gallery.view(c);
        const content = ui.div(c).row().wFull().grow();
        defer content.end();
        if (c.size.w >= 780) {
            const art = ui.div(c).column().w(c.size.w * 0.46).hFull().bg(if (c.theme.dark) .black else .white).center().p(24);
            design.artwork(c);
            art.end();
            ui.div(c).w(1).hFull().bg(c.theme.border).end();
        }
        const panel = ui.div(c).column().grow().hFull().scrollY().itemsCenter().px(22);
        defer panel.end();
        ui.spacer(c);
        const form = ui.div(c).column().wFull().maxW(348).gap(system.gap).py(18);
        defer {
            form.end();
            ui.spacer(c);
        }
        if (self.pending) |*job| {
            if (!self.done.load(.acquire)) {
                c.animating = true;
                ui.text(c, if (self.session == null) "Signing in…" else "Signing out…", .{});
                return;
            }
            self.finish(job.await(self.io));
        }
        if (self.session) |s| {
            ui.text(c, "Signed in as", .{ .color = c.theme.muted });
            ui.text(c, s.user_id, .{});
            ui.text(c, "Sign out before closing to revoke this session.", .{ .color = c.theme.muted });
            if (ui.button(c, "Sign out", .{}).clicked) self.start(.{ .logout = s });
        } else {
            {
                const intro = ui.div(c).column().gap(6).pb(6);
                defer intro.end();
                system.heading(c, "Sign in to Matrix");
                ui.text(c, "Use your existing Matrix account.", .{ .color = c.theme.muted, .size = 14 });
            }
            if (system.field(c, &self.server, "Homeserver", "https://matrix.example.org", false)) self.user.focus();
            if (system.field(c, &self.user, "Username or Matrix ID", "@name:example.org", false)) self.password.focus();
            const submitted = system.field(c, &self.password, "Password", "Enter password", true);
            if (system.primary(c, "Sign in") or submitted) self.submit();
        }
        if (self.pending != null) c.animating = true;
        if (self.message) |message| ui.text(c, message, .{});
        if (self.details) ui.text(c, "Experimental password login. Sessions stay in memory.", .{ .color = c.theme.muted });
        const footer = ui.div(c).row().wFull().justifyCenter();
        defer footer.end();
        if (design.link(c, if (self.details) "Close" else "About this build")) self.details = !self.details;
    }
};

test "build details open and close without a session" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix"));
    try tester.clickText("About this build");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Experimental password login. Sessions stay in memory."));
    try tester.clickText("Close");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("About this build"));
    try std.testing.expect(!state.details);
}

test "empty sign-in stays offline and explains required fields" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Sign in");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Enter your homeserver, username and password."));
}

test "insecure remote URL is rejected and the password is cleared" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("https://matrix.example.org");
    tester.typeText("http://matrix.test");
    try tester.clickText("@name:example.org");
    tester.typeText("alice");
    try tester.clickText("Enter password");
    tester.typeText("synthetic");
    try std.testing.expect(!tester.hasText("synthetic"));
    tester.key(.enter);
    try settleRequest(&state, &tester);
    try std.testing.expect(state.password.text().len == 0);
    try std.testing.expect(tester.hasText("Enter a valid HTTPS homeserver URL."));
    try tester.clickText("Enter password");
    _ = tester.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expect(state.password.text().len == 0);
}

pub fn settleRequest(state: *State, tester: *ui.Tester) !void {
    for (0..1600) |_| {
        tester.settle(0.05);
        if (state.pending == null) return;
        try std.Io.sleep(state.io, .fromMilliseconds(20), .awake);
    }
    return error.RequestTimeout;
}

test "dark by default, components change the app theme without losing the form" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    state.user.set("alice");
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.ctx.theme.dark);
    try tester.clickText("UI components");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Buttons"));
    try tester.clickText("Paper");
    tester.settle(0.2);
    try std.testing.expect(!tester.ctx.theme.dark);
    try tester.clickText("Back");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Sign in"));
    try std.testing.expectEqualStrings("alice", state.user.text());
    try std.testing.expect(!tester.ctx.theme.dark);
}

test "component examples filter rooms and remain reachable on narrow windows" {
    var state: State = .{ .io = std.testing.io, .components = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Find a room");
    tester.typeText("MOR");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Morgan"));
    try std.testing.expect(!tester.hasText("Zatrix design"));
    try tester.clickText("Clear search");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix design"));
    tester.resize(375, 640);
    tester.settle(0.2);
    try tester.clickText("Cobalt");
    tester.settle(0.2);
    try std.testing.expectEqual(@as(usize, 2), state.gallery.preset);
    try tester.clickText("Back");
    tester.settle(0.2);
    try tester.clickText("Sign in");
    tester.settle(0.2);
    try std.testing.expect(state.message != null);
}
