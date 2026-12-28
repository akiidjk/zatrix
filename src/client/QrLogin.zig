//! Sign-in with a QR code (MSC4108 of 2024) and the device authorization grant (RFC 8628). `signIn` is
//! the new device and `link` the one that is signed in already. Either shows the code, and the other one
//! enters it. Both run off the UI thread, which draws `Progress` and answers what it asks.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const Action = @import("Action.zig");
const BrowserAuth = @import("BrowserAuth.zig");
const qr = matrix.qr_login;
const oauth = matrix.oauth;
const HttpClient = matrix.HttpClient;
const scheme_policy = session_mod.scheme_policy;
/// Everything here is about secrets.
const a = session_mod.zeroing_gpa;
const gpa = std.heap.c_allocator;
const Text = []const u8;

pub const Secrets = qr.Secrets;

pub const Step = enum(u8) {
    connecting,
    /// `Progress.code` waits for the other device.
    show_code,
    /// The user types the two digits that the other device shows.
    enter_digits,
    /// The user types `Progress.digits` into the other device.
    show_digits,
    /// The user approves the sign-in on the page of the server, which the signed-in device opens.
    approve,
    /// The keys are on their way.
    finishing,
};

pub const Question = enum(u8) { none, device_exists, secrets };

/// Between the job and the UI thread. The job writes each field once, before the step or the question
/// that is about it, so the UI thread can borrow them until `deinit`.
pub const Progress = struct {
    step: std.atomic.Value(Step) = .init(.connecting),
    /// The bytes of the code to show.
    code: []u8 = &.{},
    digits: [2]u8 = @splat(0),
    /// What the page of the server asks for or shows. Only the new device knows it.
    user_code: []u8 = &.{},
    /// The page to open. Only on the device that is signed in.
    page: []u8 = &.{},

    typed: [2]u8 = @splat(0),
    is_typed: std.Io.Event = .unset,

    question: std.atomic.Value(Question) = .init(.none),
    /// What `Question.device_exists` asks about.
    device_id: []u8 = &.{},
    /// Null if nobody knows, which ends the login.
    exists: ?bool = null,
    /// Null if this device does not have them all.
    secrets: ?OwnedSecrets = null,
    is_answered: std.Io.Event = .unset,

    /// Only once the job has ended.
    pub fn deinit(self: *Progress) void {
        for ([_][]u8{ self.code, self.user_code, self.page, self.device_id }) |bytes| a.free(bytes);
        std.crypto.secureZero(u8, &self.digits);
        std.crypto.secureZero(u8, &self.typed);
        if (self.secrets) |*secrets| secrets.deinit();
        self.* = .{};
    }

    pub fn enterDigits(self: *Progress, io: std.Io, digits: [2]u8) void {
        if (self.is_typed.isSet()) return;
        self.typed = digits;
        self.is_typed.set(io);
    }

    pub fn answerExists(self: *Progress, io: std.Io, exists: ?bool) void {
        self.exists = exists;
        self.answered(io);
    }

    /// Copies them.
    pub fn answerSecrets(self: *Progress, io: std.Io, secrets: ?Secrets) void {
        self.secrets = if (secrets) |found| OwnedSecrets.init(found) catch null else null;
        self.answered(io);
    }

    fn answered(self: *Progress, io: std.Io) void {
        self.question.store(.none, .release);
        self.is_answered.set(io);
    }

    fn ask(self: *Progress, io: std.Io, question: Question) error{Canceled}!void {
        self.is_answered.reset();
        self.question.store(question, .release);
        try self.is_answered.wait(io);
    }

    fn enter(self: *Progress, step: Step) void {
        self.step.store(step, .release);
    }
};

pub const OwnedSecrets = struct {
    arena: std.heap.ArenaAllocator,
    value: Secrets,

    pub fn init(secrets: Secrets) error{OutOfMemory}!OwnedSecrets {
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        return .{ .value = try Action.clone(arena.allocator(), secrets), .arena = arena };
    }

    pub fn deinit(self: *OwnedSecrets) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// How the two devices find each other.
pub const Start = union(enum) {
    /// This device shows the code. The new device names its homeserver here.
    show: Text,
    /// The bytes of the code that the other device shows.
    scan: Text,
};

pub const Options = struct {
    /// Tests have shorter ones.
    second: std.Io.Duration = .fromSeconds(1),
    /// For all that both users and servers have to do.
    timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10 * 60), .clock = .awake } },

    fn seconds(self: Options, count: u64) std.Io.Duration {
        return .fromNanoseconds(self.second.nanoseconds * @as(i96, @intCast(@min(count, 3600))));
    }
};

pub const Error = error{ Canceled, ConcurrencyUnavailable, OutOfMemory };

pub const Outcome = union(enum) {
    signed_in: struct {
        session: matrix.auth.Session,
        oauth: session_mod.OAuth,
        /// Null if the other device did not send them. The user can still verify this one.
        secrets: ?OwnedSecrets,
    },
    failure: Text,
};

const Stop = Error || error{Stopped};

const no_answer = i18n.mark("The other device or the server did not answer in time. Try again.");
const lost = i18n.mark("The connection to the other device was lost. Try again with a new code.");
const confused = i18n.mark("The other device sent something unexpected. Try again with a new code.");
const unsupported = i18n.mark("This server does not support sign-in with a QR code.");
const refused = i18n.mark("The sign-in was refused.");
const unfinished = i18n.mark("The server did not finish the sign-in. Try again.");
/// A canceled login holds up the window for this long at most.
const farewell_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
/// How long the new device may take to be known to the server.
const exists_tries = 10;
/// How long the new device waits for the keys.
const secrets_seconds = 60;

/// One side of the login.
const Link = struct {
    client: *HttpClient,
    io: std.Io,
    options: Options,
    deadline: std.Io.Timeout,
    progress: *Progress,
    rendezvous: ?qr.Rendezvous = null,
    channel: ?qr.Channel = null,
    has_left: bool = false,
    /// Set together with `error.Stopped`.
    failure: Text = unfinished,

    fn init(client: *HttpClient, io: std.Io, progress: *Progress, options: Options) Link {
        return .{ .client = client, .io = io, .options = options, .deadline = options.timeout.toDeadline(io), .progress = progress };
    }

    fn deinit(self: *Link) void {
        if (self.channel) |*channel| channel.close();
        if (self.rendezvous) |*rendezvous| rendezvous.deinit(a);
    }

    fn stop(self: *Link, failure: Text) error{Stopped} {
        self.failure = failure;
        return error.Stopped;
    }

    /// Ends the login for both sides: says why if that is possible, and else closes the rendezvous.
    /// Works in a canceled job too, and takes only a moment. Does nothing the second time.
    fn leave(self: *Link, message: ?qr.Message) void {
        if (self.has_left) return;
        self.has_left = true;
        const before = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(before);
        if (self.rendezvous == null) return;
        const options: qr.Options = .{ .scheme_policy = scheme_policy, .timeout = farewell_timeout.toDeadline(self.io) };
        if (message) |reason| if (self.channel) |*channel| said: {
            const payload = channel.seal(a, reason) catch break :said;
            defer a.free(payload);
            var sent = self.rendezvous.?.send(self.client, a, payload, options) catch break :said;
            defer sent.deinit(a);
            // The other side closes the rendezvous once it has read this.
            if (sent == .done) return;
        };
        var closed = self.rendezvous.?.close(self.client, a, options) catch return;
        closed.deinit(a);
    }

    /// Whether the server has the device that the other side proposed.
    fn exists(self: *Link) Stop!bool {
        try self.progress.ask(self.io, .device_exists);
        return self.progress.exists orelse self.stop(i18n.mark("The server did not say if it knows the new device. Nothing was given to it. Try again."));
    }

    fn sleep(self: *Link, duration: std.Io.Duration) Stop!void {
        try std.Io.sleep(self.io, duration, .awake);
        if (self.deadline.toDurationFromNow(self.io)) |left| if (left.raw.nanoseconds <= 0) return self.stop(no_answer);
    }

    /// The next payload of the other device, or null if there is none yet. The caller frees it.
    fn poll(self: *Link) Stop!?[]u8 {
        switch (try self.rendezvous.?.receive(self.client, a, .{ .scheme_policy = scheme_policy })) {
            .payload => |payload| return payload,
            .unchanged => return null,
            .failed => |reason| {
                var outcome: qr.ReceiveOutcome = .{ .failed = reason };
                defer outcome.deinit(a);
                // One request that got lost or came too early says nothing.
                return if (Action.Failure.from(reason, self.io).retryable) null else self.stop(lost);
            },
        }
    }

    fn receive(self: *Link) Stop![]u8 {
        while (true) {
            if (try self.poll()) |payload| return payload;
            try self.sleep(self.options.seconds(1));
        }
    }

    fn sendPayload(self: *Link, payload: Text) Stop!void {
        var sent = try self.rendezvous.?.send(self.client, a, payload, .{ .scheme_policy = scheme_policy });
        defer sent.deinit(a);
        if (sent != .done) return self.stop(lost);
    }

    fn send(self: *Link, message: qr.Message) Stop!void {
        const payload = self.channel.?.seal(a, message) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.stop(confused);
        defer a.free(payload);
        try self.sendPayload(payload);
    }

    fn open(self: *Link, payload: Text) Stop!qr.Received {
        var received = self.channel.?.open(a, payload) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.stop(confused);
        switch (received.message) {
            .failure => |failure| {
                defer received.deinit(a);
                return self.stop(reasonText(failure.reason));
            },
            .declined => {
                received.deinit(a);
                return self.stop(refused);
            },
            else => return received,
        }
    }

    /// The next message, which must be of this kind. Release it with `deinit`.
    fn expect(self: *Link, kind: std.meta.Tag(qr.Message)) Stop!qr.Received {
        const payload = try self.receive();
        defer a.free(payload);
        var received = try self.open(payload);
        if (received.message == kind) return received;
        received.deinit(a);
        return self.stop(confused);
    }

    /// Shows a code, and lets the user prove with two digits that their other device scanned it.
    fn show(self: *Link, base_url: Text, intent: qr.QrData.Intent) Stop!void {
        self.rendezvous = switch (try qr.Rendezvous.create(self.client, a, base_url, .{ .scheme_policy = scheme_policy })) {
            .rendezvous => |rendezvous| rendezvous,
            .failed => |reason| {
                var outcome: qr.CreateOutcome = .{ .failed = reason };
                defer outcome.deinit(a);
                return self.stop(if (reason == .transport) no_answer else unsupported);
            },
        };
        var offer = qr.Offer.init(self.io) catch |err| return if (err == error.Canceled) error.Canceled else self.stop(unfinished);
        defer offer.deinit();
        const data: qr.QrData = .{ .public_key = offer.public_key, .rendezvous_url = self.rendezvous.?.url, .intent = intent };
        self.progress.code = data.encode(a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.stop(unfinished);
        self.progress.enter(.show_code);
        {
            const payload = try self.receive();
            defer a.free(payload);
            var handshake = offer.accept(a, payload) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.stop(confused);
            self.channel = handshake.channel;
            defer handshake.deinit(a);
            try self.sendPayload(handshake.payload);
        }
        self.progress.enter(.enter_digits);
        while (!self.progress.is_typed.isSet()) {
            self.progress.is_typed.waitTimeout(self.io, self.deadline) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                // Can come early.
                error.Timeout => try self.sleep(.fromMilliseconds(10)),
            };
        }
        self.channel.?.confirm(&self.progress.typed) catch
            return self.stop(i18n.mark("These are not the digits of the device that scanned the code. If they were typed right, somebody else scanned it. Try again with a new code."));
    }

    /// Joins the device whose code this is, and shows the two digits.
    fn scan(self: *Link, data: qr.QrData) Stop!void {
        self.rendezvous = qr.Rendezvous.open(a, data.rendezvous_url, scheme_policy) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.stop(not_a_code);
        {
            const payload = try self.poll() orelse return self.stop(lost);
            defer a.free(payload);
            if (payload.len > 0) return self.stop(i18n.mark("Another device used this code already. Try again with a new code."));
        }
        {
            var handshake = qr.Channel.connect(a, self.io, data.public_key) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Canceled => error.Canceled,
                else => self.stop(not_a_code),
            };
            self.channel = handshake.channel;
            defer handshake.deinit(a);
            try self.sendPayload(handshake.payload);
        }
        const payload = try self.receive();
        defer a.free(payload);
        self.channel.?.finish(a, payload) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.stop(confused);
        self.progress.digits = self.channel.?.checkCode().?;
        self.progress.enter(.show_digits);
    }
};

const not_a_code = i18n.mark("This is not a code to sign in with. Take the one that the other device shows right now.");

fn parse(link_: *Link, payload: Text) Stop!qr.QrData {
    return qr.QrData.parse(payload) catch link_.stop(not_a_code);
}

/// Never the words of the other side.
fn reasonText(reason: qr.Reason) Text {
    return switch (reason) {
        .authorization_expired => i18n.mark("The sign-in was not approved in time. Try again."),
        .device_already_exists => i18n.mark("The server knows the new device already. Try again with a new code."),
        .device_not_found => i18n.mark("The server does not know the new device. Try again with a new code."),
        .unsupported_protocol => unsupported,
        .user_cancelled => i18n.mark("The sign-in was canceled on the other device."),
        .unexpected_message_received, .unknown => i18n.mark("The other device gave up. Try again with a new code."),
    };
}

/// What to tell the other side when this one stops.
fn farewell(err: Stop) ?qr.Message {
    return if (err == error.Canceled) .{ .failure = .{ .reason = .user_cancelled } } else null;
}

/// Signs in on this device, which the user approves on another one.
pub fn signIn(client: *HttpClient, io: std.Io, start: Start, progress: *Progress, options: Options) Error!Outcome {
    var link_: Link = .init(client, io, progress, options);
    defer link_.deinit();
    return signInWith(&link_, start) catch |err| {
        link_.leave(farewell(err));
        return if (err == error.Stopped) .{ .failure = link_.failure } else @as(Error, @errorCast(err));
    };
}

fn signInWith(self: *Link, start: Start) Stop!Outcome {
    // What the server is called until its address is known.
    const base_url = switch (start) {
        .show => |server| shown: {
            var metadata = try serverMetadata(self, server);
            metadata.deinit(a);
            try self.show(server, .login);
            var received = try self.expect(.protocols);
            defer received.deinit(a);
            const offered = received.message.protocols;
            if (!offered.device_authorization_grant) {
                self.leave(.{ .failure = .{ .reason = .unsupported_protocol } });
                return self.stop(unsupported);
            }
            break :shown try resolve(self, offered.homeserver);
        },
        .scan => |payload| scanned: {
            const data = try parse(self, payload);
            if (data.intent != .reciprocate) return .{ .failure = i18n.mark("The device with this code is not signed in either. Show a code on a device that is.") };
            try self.scan(data);
            break :scanned try resolve(self, data.intent.reciprocate);
        },
    };
    defer a.free(base_url);
    var metadata = try serverMetadata(self, base_url);
    defer metadata.deinit(a);

    var registered = try BrowserAuth.register(self.client, a, metadata.registration_endpoint orelse return self.stop(i18n.mark("This server does not let new apps sign in.")), true);
    defer registered.deinit(a);
    if (registered == .failed) return self.stop(i18n.mark("The server did not accept Zatrix as an app."));
    const client_id = registered.registration.client_id;
    const device_id = BrowserAuth.newDeviceId(self.io);
    const scope = oauth.buildMatrixScope(a, &device_id) catch return error.OutOfMemory;
    defer a.free(scope);
    var requested = try oauth.requestDeviceAuthorization(self.client, a, metadata.device_authorization_endpoint.?, .{ .client_id = client_id, .scope = scope }, .{ .scheme_policy = scheme_policy });
    defer requested.deinit(a);
    if (requested == .failed) return self.stop(unfinished);
    const granted = requested.authorization;

    try self.send(.{ .protocol = .{
        .device_id = &device_id,
        .verification_uri = granted.verification_uri,
        .verification_uri_complete = granted.verification_uri_complete,
    } });
    {
        var accepted = try self.expect(.protocol_accepted);
        accepted.deinit(a);
    }
    self.progress.user_code = try a.dupe(u8, granted.user_code);
    self.progress.enter(.approve);

    var tokens = try waitForTokens(self, metadata.token_endpoint, client_id, granted);
    defer tokens.deinit(a);
    const identified = try BrowserAuth.identify(self.client, gpa, base_url, tokens, &device_id);
    if (identified == .failure) {
        try BrowserAuth.revoke(self.client, a, metadata, client_id, tokens);
        return self.stop(identified.failure);
    }
    var session = identified.signed_in.session;
    errdefer session.deinit(gpa);
    const kept: session_mod.OAuth = try (session_mod.OAuth{
        .client_id = client_id,
        .token_endpoint = metadata.token_endpoint,
        .revocation_endpoint = metadata.revocation_endpoint,
    }).clone(gpa);
    self.progress.enter(.finishing);
    // The session is good, whatever happens to the keys. A cancellation keeps it too.
    const secrets = receiveSecrets(self) catch null;
    self.leave(null);
    return .{ .signed_in = .{ .session = session, .oauth = kept, .secrets = secrets } };
}

fn receiveSecrets(self: *Link) Stop!OwnedSecrets {
    try self.send(.success);
    self.deadline = (std.Io.Timeout{ .duration = .{ .raw = self.options.seconds(secrets_seconds), .clock = .awake } }).toDeadline(self.io);
    var received = try self.expect(.secrets);
    defer received.deinit(a);
    return .init(received.message.secrets);
}

/// Asks no more often than the server allows, and slower for good each time it says so.
fn waitForTokens(self: *Link, token_endpoint: Text, client_id: Text, granted: oauth.DeviceAuthorization) Stop!oauth.OAuthTokens {
    var interval = granted.interval_s;
    var waited: u64 = 0;
    // Servers keep a rendezvous for a minute or so, and the page can take longer. The sign-in then only
    // lacks the keys.
    var is_alone = false;
    while (waited < granted.expires_in_s) {
        try self.sleep(self.options.seconds(interval));
        waited +|= interval;
        // The other side can give up while the user is on the page.
        const said = if (is_alone) null else self.poll() catch |err| if (err == error.Stopped) gone: {
            is_alone = true;
            break :gone null;
        } else return err;
        if (said) |payload| {
            defer a.free(payload);
            var received = try self.open(payload);
            received.deinit(a);
            return self.stop(confused);
        }
        var outcome = try oauth.pollDeviceToken(self.client, a, token_endpoint, .{ .client_id = client_id, .device_code = granted.device_code }, .{ .scheme_policy = scheme_policy });
        switch (outcome) {
            .tokens => |tokens| return tokens,
            .authorization_pending => {},
            .slow_down => interval +|= 5,
            .access_denied => {
                self.leave(.declined);
                return self.stop(refused);
            },
            .expired_token => break,
            .failed => |failure| {
                const is_lost = failure == .transport;
                outcome.deinit(a);
                if (!is_lost) return self.stop(unfinished);
                interval +|= 5;
            },
        }
    }
    self.leave(.{ .failure = .{ .reason = .authorization_expired } });
    return self.stop(reasonText(.authorization_expired));
}

/// The address of a server that the other side named, or that it gave.
fn resolve(self: *Link, homeserver: Text) Stop![]u8 {
    const name = matrix.ServerName.parse(homeserver) catch return a.dupe(u8, homeserver);
    var outcome = matrix.discovery.discover(self.client, a, name, .{}) catch |err| switch (err) {
        // Parsed above.
        error.InvalidServerName => unreachable,
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| return e,
    };
    defer outcome.deinit(a);
    // Without a well-known document, the name is the address.
    return switch (outcome) {
        .discovered => |found| a.dupe(u8, found.base_url),
        .ignore => std.mem.concat(a, u8, &.{ "https://", homeserver }),
        else => self.stop(i18n.mark("The homeserver of the other device could not be found.")),
    };
}

/// What the code or the first message says: the server name, as the specification wants, if it leads to
/// the address of the session, and else that address.
fn homeserverName(self: *Link, base_url: Text, user_id: Text) Stop![]u8 {
    const name = if (std.mem.findScalar(u8, user_id, ':')) |colon| user_id[colon + 1 ..] else "";
    if (std.mem.startsWith(u8, base_url, "https:")) if (matrix.ServerName.parse(name)) |_| {
        if (resolve(self, name)) |found| {
            defer a.free(found);
            if (std.mem.eql(u8, found, base_url)) return a.dupe(u8, name);
        } else |err| if (err != error.Stopped) return err;
    } else |_| {};
    return a.dupe(u8, base_url);
}

fn serverMetadata(self: *Link, base_url: Text) Stop!oauth.AuthMetadata {
    var found = try oauth.getAuthMetadata(self.client, a, base_url, .{ .scheme_policy = scheme_policy });
    if (found == .metadata and found.metadata.supportsDeviceAuthorization()) return found.metadata;
    defer found.deinit(a);
    if (found == .failed) switch (found.failed) {
        .invalid_base_url, .insecure_base_url => return self.stop(i18n.mark("Enter a valid HTTPS homeserver URL.")),
        .transport => return self.stop(i18n.mark("The server cannot be reached. Try again.")),
        else => {},
    };
    return self.stop(unsupported);
}

/// Signs in another device from this one, and gives it the keys. The result is what went wrong, or null.
/// It has no access token: the UI thread asks the server and the crypto store through the worker.
pub fn link(client: *HttpClient, io: std.Io, base_url: Text, user_id: Text, start: Start, progress: *Progress, options: Options) Error!?Text {
    var link_: Link = .init(client, io, progress, options);
    defer link_.deinit();
    linkWith(&link_, base_url, user_id, start) catch |err| {
        link_.leave(farewell(err));
        return if (err == error.Stopped) link_.failure else @as(Error, @errorCast(err));
    };
    return null;
}

fn linkWith(self: *Link, base_url: Text, user_id: Text, start: Start) Stop!void {
    const homeserver = try homeserverName(self, base_url, user_id);
    defer a.free(homeserver);
    switch (start) {
        .show => try self.show(base_url, .{ .reciprocate = homeserver }),
        .scan => |payload| {
            const data = try parse(self, payload);
            if (data.intent != .login) return self.stop(i18n.mark("The device with this code is signed in already. Show a code on the new device."));
            try self.scan(data);
            try self.send(.{ .protocols = .{ .homeserver = homeserver, .device_authorization_grant = true } });
        },
    }
    var received = try self.expect(.protocol);
    defer received.deinit(a);
    const proposed = received.message.protocol;
    self.progress.device_id = try a.dupe(u8, proposed.device_id);
    // Otherwise the page could give somebody else a device that the user already has.
    if (try self.exists()) {
        self.leave(.{ .failure = .{ .reason = .device_already_exists } });
        return self.stop(reasonText(.device_already_exists));
    }
    try self.send(.protocol_accepted);
    self.progress.page = try a.dupe(u8, proposed.verification_uri_complete orelse proposed.verification_uri);
    self.progress.enter(.approve);
    {
        var success = try self.expect(.success);
        success.deinit(a);
    }
    self.progress.enter(.finishing);
    // The other side only claims it. Without the device the keys would go to nobody knows whom.
    for (0..exists_tries) |_| {
        if (try self.exists()) break;
        try self.sleep(self.options.seconds(1));
    } else {
        self.leave(.{ .failure = .{ .reason = .device_not_found } });
        return self.stop(reasonText(.device_not_found));
    }
    try self.progress.ask(self.io, .secrets);
    const secrets = self.progress.secrets orelse return self.stop(i18n.mark("The new device is signed in, but this one could not give it the keys. Verify it instead."));
    try self.send(.{ .secrets = secrets.value });
}
