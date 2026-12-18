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
    const env = if (nanoui.Init == std.process.Init) init.minimal.environ else init.environ;
    var vars = try env.createMap(gpa);
    defer vars.deinit();
    state.data_root = vars.get("LOCALAPPDATA") orelse vars.get("XDG_DATA_HOME") orelse "";
    const fallback = if (state.data_root.len == 0) try std.fs.path.join(gpa, &.{ vars.get("HOME") orelse "", ".local", "share" }) else null;
    defer if (fallback) |path| gpa.free(path);
    if (fallback) |path| state.data_root = path;
    const args = if (nanoui.Init == std.process.Init) init.minimal.args else init.args;
    var iter = try args.iterateAllocator(gpa);
    defer iter.deinit();
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--preview")) state.preview = true;
        if (std.mem.eql(u8, arg, "--paper")) state.gallery.preset = 1;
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

const Credentials = struct {
    server: []const u8,
    user: []const u8,
    password: []u8,
    token: []u8,
    registering: bool,

    fn deinit(self: Credentials) void {
        for ([_][]u8{ self.password, self.token }) |buf| {
            std.crypto.secureZero(u8, buf);
            gpa.free(buf);
        }
    }
};

const Request = union(enum) {
    authenticate: Credentials,
    logout: auth.Session,

    fn run(req: Request, io: std.Io, done: *std.atomic.Value(bool)) Result {
        defer done.store(true, .release);
        var client = matrix.HttpClient.init(gpa, io);
        defer client.deinit();
        switch (req) {
            .authenticate => |fields| {
                defer fields.deinit();
                if (fields.registering) {
                    const result = @import("registration.zig").create(&client, gpa, io, fields.server, fields.user, fields.password, fields.token) catch
                        return .{ .failure = "Could not complete registration." };
                    return switch (result) {
                        .success => |session| .{ .signed_in = session },
                        .failure => |message| .{ .failure = message },
                    };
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
    workspace: @import("Workspace.zig") = .{},
    preview: bool = false,
    data_root: []const u8 = "",
    gallery: Gallery = .{},
    components: bool = false,
    details: bool = false,
    server: ui.TextBuffer = .{},
    user: ui.TextBuffer = .{},
    registering: bool = false,
    token: ui.TextBuffer = .{},
    password: ui.TextBuffer = .{},
    message: ?[]const u8 = null,
    session: ?auth.Session = null,
    pending: ?std.Io.Future(Result) = null,
    done: std.atomic.Value(bool) = .init(false),

    fn clearSecrets(self: *State) void {
        std.crypto.secureZero(u8, self.password.buf.allocatedSlice());
        self.password.set("");
        std.crypto.secureZero(u8, self.token.buf.allocatedSlice());
        self.token.set("");
    }

    pub fn deinit(self: *State) void {
        self.workspace.deinit(self.io);
        if (self.pending) |*job| self.finish(job.cancel(self.io));
        if (self.session) |*s| s.deinit(gpa);
        self.clearSecrets();
        self.password.deinit();
        self.token.deinit();
        self.gallery.query.deinit();
        self.server.deinit();
        self.user.deinit();
    }

    fn finish(self: *State, result: Result) void {
        self.pending = null;
        switch (result) {
            .signed_in => |s| {
                self.session = s;
                self.registering = false;
            },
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
        if (self.registering and std.mem.findAny(u8, user, "@:") != null) {
            self.message = "Enter a username without @ or a server name.";
            return;
        }
        if (server.len > 2048 or user.len > 255 or password.len > 4096 or self.token.text().len > 4096) {
            self.message = "One of the fields is too long.";
            return;
        }
        const secret = gpa.dupe(u8, password) catch {
            self.message = "Not enough memory.";
            return;
        };
        const token = gpa.dupe(u8, self.token.text()) catch {
            std.crypto.secureZero(u8, secret);
            gpa.free(secret);
            self.message = "Not enough memory.";
            return;
        };
        self.clearSecrets();
        self.start(.{ .authenticate = .{ .server = server, .user = user, .password = secret, .token = token, .registering = self.registering } });
    }

    // The form stays hidden and its buffers remain alive until the job joins.
    fn start(self: *State, req: Request) void {
        self.message = null;
        self.done.store(false, .monotonic);
        self.pending = self.io.concurrent(Request.run, .{ req, self.io, &self.done }) catch {
            if (req == .authenticate) req.authenticate.deinit();
            self.message = "Cannot start a background task.";
            return;
        };
    }

    pub fn view(self: *State, c: *ui.Context) void {
        if (self.pending) |*job| if (self.done.load(.acquire)) {
            self.finish(job.await(self.io));
        };
        const system = design.presets[self.gallery.preset];
        system.apply(c);
        const root = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer root.end();
        {
            const bar = ui.div(c).row().wFull().itemsCenter().justifyBetween().px(if (c.size.w < 600) 14 else 28).py(15);
            defer bar.end();
            design.brand(c);
            if (self.session != null and self.pending == null) {
                ui.text(c, self.session.?.user_id, .{ .size = 14, .truncate = .ellipsis });
                if (design.link(c, "Sign out")) {
                    self.workspace.deinit(self.io);
                    self.start(.{ .logout = self.session.? });
                }
            } else if (self.preview) {
                ui.text(c, "@alex:example.org", .{ .size = 14 });
                if (design.link(c, "Exit preview")) {
                    self.workspace.deinit(self.io);
                    self.preview = false;
                }
            } else if (self.pending == null and design.link(c, if (self.components) "Back" else "UI components")) {
                self.components = !self.components;
                self.clearSecrets();
            }
        }
        ui.divider(c);
        if (self.components) return self.gallery.view(c);
        if (self.pending == null and (self.preview or self.session != null)) {
            if (self.message) |msg| ui.text(c, msg, .{});
            return self.workspace.view(c, system, self.io, self.data_root, if (self.session) |*s| s else null);
        }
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
        if (self.pending != null) {
            c.animating = true;
            ui.text(c, if (self.registering) "Creating account…" else if (self.session == null) "Signing in…" else "Signing out…", .{});
            return;
        }
        {
            {
                const intro = ui.div(c).column().gap(6).pb(6);
                defer intro.end();
                system.heading(c, if (self.registering) "Create a Matrix account" else "Sign in to Matrix");
                ui.text(c, if (self.registering) "Choose a username on your homeserver." else "Use your existing Matrix account.", .{ .color = c.theme.muted, .size = 14 });
            }
            const server_enter = system.field(c, &self.server, "Homeserver", "https://matrix.example.org", false);
            const user_enter = system.field(c, &self.user, if (self.registering) "Username" else "Username or Matrix ID", if (self.registering) "name" else "@name:example.org", false);
            const submitted = system.field(c, &self.password, "Password", "Enter password", true);
            const token_submitted = self.registering and system.field(c, &self.token, "Registration token (optional)", "Invitation token", true);
            // Move focus after building all fields so Enter reaches only one field.
            if (server_enter) self.user.focus();
            if (user_enter) self.password.focus();
            if (self.registering and submitted) self.token.focus();
            if (server_enter or user_enter or (self.registering and submitted)) c.changed = true;
            ui.text(c, "Messages are cached unencrypted on this device, even after sign-out.", .{ .size = 13, .color = c.theme.muted, .wrap = true });
            if (system.primary(c, if (self.registering) "Create account" else "Sign in") or (submitted and !self.registering) or token_submitted) self.submit();
        }
        if (self.pending != null) c.animating = true;
        if (self.message) |message| ui.text(c, message, .{});
        {
            const footer = ui.div(c).row().wFull().justifyCenter();
            defer footer.end();
            if (self.session == null and self.pending == null and design.link(c, if (self.registering) "Back to sign in" else "Create account")) {
                self.registering = !self.registering;
                self.message = null;
                self.details = false;
                self.clearSecrets();
            }
            if (design.link(c, if (self.details) "Close" else "About this build")) self.details = !self.details;
        }
        if (self.details) ui.text(c, "Experimental password login. Sessions stay in memory.", .{ .size = 13, .color = c.theme.muted, .wrap = true });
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

test "build details Close link stays reachable near the bottom edge" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 400 });
    defer tester.deinit();
    tester.settle(0.2);
    const about = tester.findText("About this build") orelse return error.TextNotFound;
    tester.resize(800, @ceil(about.y + about.h + 8));
    tester.settle(0.2);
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

test "registration uses a local username and never carries secrets across forms" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 640 });
    defer tester.deinit();
    state.server.set("https://matrix.test");
    state.user.set("@alice:matrix.test");
    state.password.set("synthetic");
    tester.settle(0.2);
    try tester.clickText("Create account");
    tester.settle(0.2);
    try std.testing.expect(state.password.text().len == 0);
    state.password.set("synthetic");
    try tester.clickText("Create account");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Enter a username without @ or a server name."));
    try tester.clickText("Back to sign in");
    tester.settle(0.2);
    try std.testing.expect(state.password.text().len == 0);
    try std.testing.expect(tester.hasText("Sign in"));
}

test "Enter advances from the registration password to the invitation token" {
    var state: State = .{ .io = std.testing.io, .registering = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Enter password");
    tester.typeText("synthetic");
    tester.key(.enter);
    tester.settle(0.2);
    try std.testing.expect(state.message == null);
    tester.typeText("invitation");
    try std.testing.expect(state.token.text().len == 10);
    try tester.clickText("Back to sign in");
    tester.settle(0.2);
    try std.testing.expect(state.token.text().len == 0);
}

test "workspace opens a selected room and filters the list" {
    var state: State = .{ .io = std.testing.io };
    defer state.deinit();
    state.preview = true;
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1040, .height = 720 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Conversations"));
    try tester.clickText("Engineering");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Encrypted message"));
    state.workspace.query.set("engin");
    tester.settle(0.2);
    try std.testing.expect(!tester.hasText("Zatrix design"));
}

test "failed refresh warns even when a cached message remains visible" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 960, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    state.workspace.reader.failed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Could not refresh messages"));
}

test "compact workspace navigates between rooms and timeline" {
    var state: State = .{ .io = std.testing.io, .preview = true };
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 375, .height = 680 });
    defer tester.deinit();
    tester.settle(0.2);
    try tester.clickText("Engineering");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Encrypted message"));
    try tester.clickText("Rooms");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Conversations"));
    try std.testing.expect(!tester.hasText("Encrypted message"));
}
