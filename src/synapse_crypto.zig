//! Live encrypted chat against the disposable Synapse fixture: `zig build synapse -Dcrypto=true`.
//! Two synthetic users drive the desktop state, its worker and `Action` requests. Passwords arrive
//! on stdin, secret stores are fakes, and nothing secret or written by a user is logged.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const desktop = @import("main.zig");
const Inbox = @import("Inbox.zig");
const Action = Inbox.Action;

const Text = []const u8;
/// Wall time before a wait gives up.
const wait_limit_s = 90;
const room_name = "Encrypted probe";

const Deadline = struct {
    io: std.Io,
    end: std.Io.Timestamp,

    fn start(io: std.Io) Deadline {
        return .{ .io = io, .end = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(wait_limit_s)) };
    }

    fn open(self: Deadline) bool {
        return std.Io.Timestamp.now(self.io, .awake).nanoseconds < self.end.nanoseconds;
    }
};

/// One signed-in Zatrix window with its own cache and keyring.
const Device = struct {
    state: desktop.State,
    tester: ui.Tester,

    fn open(init: std.process.Init, root: Text, fake: *desktop.SecretStore.Fake) !*Device {
        const self = try init.gpa.create(Device);
        errdefer init.gpa.destroy(self);
        self.state = .{ .io = init.io, .data_root = root, .secret_store = fake.store() };
        errdefer self.state.deinit();
        // Tall enough that the whole short timeline is rendered.
        try self.tester.init(init.gpa, .init(&self.state, desktop.State.view), .{ .width = 1100, .height = 2000 });
        errdefer self.tester.deinit();
        try desktop.settleRequest(&self.state, &self.tester);
        return self;
    }

    fn close(self: *Device, gpa: std.mem.Allocator) void {
        self.tester.deinit();
        self.state.deinit();
        gpa.destroy(self);
    }

    fn signIn(self: *Device, server: Text, user: Text, password: Text) !void {
        self.state.server.set(server);
        self.state.user.set(user);
        self.state.password.set(password);
        self.tester.settle(0.2);
        try self.tester.clickText("Remember this device");
        self.tester.settle(0.2);
        try self.tester.clickText("Sign in");
        try desktop.settleRequest(&self.state, &self.tester);
        if (self.state.session == null or !self.state.remembered) return error.ExpectedSession;
    }

    fn worker(self: *Device) *Inbox.Worker {
        return &self.state.workspace.worker;
    }

    fn userId(self: *Device) Text {
        return self.state.session.?.user_id;
    }

    fn room(self: *Device, id: Text) ?Inbox.Room {
        for (self.worker().rooms.items) |item| if (std.mem.eql(u8, item.id, id)) return item;
        return null;
    }

    /// Clicks the room in the sidebar. The other probe leaves Alice with a second room.
    fn openRoom(self: *Device, id: Text, name: Text) !void {
        const deadline: Deadline = .start(self.state.io);
        while (deadline.open()) {
            try pump(self.state.io, &.{self});
            if (self.room(id) == null or !self.tester.hasText(name)) continue;
            try self.tester.clickText(name);
            try pump(self.state.io, &.{self});
            if (std.mem.eql(u8, self.state.workspace.selected orelse "", id)) return;
        }
        return error.RoomNotOpened;
    }

    /// A message of the timeline that the window shows, as `Inbox.Reader` read it.
    fn message(self: *Device, event_id: Text) ?Inbox.Message {
        for (self.state.workspace.reader.messages.items) |item| {
            if (std.mem.eql(u8, item.event_id orelse continue, event_id)) return item;
        }
        return null;
    }

    fn messageByBody(self: *Device, body: Text) ?Inbox.Message {
        for (self.state.workspace.reader.messages.items) |item| {
            if (item.delivery == .synced and std.mem.eql(u8, item.body, body)) return item;
        }
        return null;
    }

    fn flow(self: *Device, flow_id: Text) ?Inbox.Crypto.Verification {
        for (self.worker().verifications.items) |item| {
            if (std.mem.eql(u8, item.flow_id, flow_id)) return item;
        }
        return null;
    }
};

fn pump(io: std.Io, devices: []const *Device) !void {
    for (devices) |device| {
        device.tester.settle(0.05);
        const worker = device.worker();
        if (worker.storage_failed or worker.offline or worker.invalid_reason != null) return error.SyncFailed;
    }
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
}

fn wait(io: std.Io, devices: []const *Device, label: Text, context: anytype, comptime ready: fn (@TypeOf(context)) bool) !void {
    const deadline: Deadline = .start(io);
    while (deadline.open()) {
        try pump(io, devices);
        if (ready(context)) return;
    }
    std.log.err("timed out waiting for {s}", .{label});
    return error.Timeout;
}

/// Submits `request` on `device` and returns its finished action. The window is not ticked
/// meanwhile, because the workspace would consume the outcome.
fn act(io: std.Io, device: *Device, others: []const *Device, request: Action.Request) !Action {
    const state = &device.state;
    const worker = device.worker();
    const id = worker.submit(request) orelse return error.SubmitRefused;
    const deadline: Deadline = .start(io);
    while (deadline.open()) {
        if (worker.poll(io, state.data_root, &state.session.?, state.secret_store, state.remembered)) {
            state.workspace.reader.dirty = true;
        }
        var done = worker.takeCompletedActions();
        defer Inbox.Worker.freeActionList(&done);
        for (done.items, 0..) |action, index| if (action.id == id) {
            var mine = done.orderedRemove(index);
            switch (mine.outcome.?) {
                .failed => |failure| {
                    std.log.err("{s} failed: {s} (HTTP {?d})", .{ @tagName(request), @tagName(failure.kind), failure.status });
                    mine.deinit();
                    return error.ActionFailed;
                },
                else => return mine,
            }
        };
        try pump(io, others);
    }
    std.log.err("{s} did not finish", .{@tagName(request)});
    return error.Timeout;
}

fn expectDone(io: std.Io, device: *Device, others: []const *Device, request: Action.Request) !void {
    var action = try act(io, device, others, request);
    defer action.deinit();
    if (action.outcome.? != .done) return error.UnexpectedOutcome;
}

/// Clicks `label` once the encryption panel of `device` shows it and runs no request.
fn press(io: std.Io, device: *Device, others: []const *Device, label: Text) !void {
    const deadline: Deadline = .start(io);
    while (deadline.open()) {
        try pump(io, others);
        try pump(io, &.{device});
        const setup = &device.state.workspace.setup;
        if (setup.running != null or device.worker().hasPendingActions() or !device.tester.hasText(label)) continue;
        try device.tester.clickText(label);
        try pump(io, &.{device});
        return;
    }
    std.log.err("no button {s}", .{label});
    return error.Timeout;
}

/// Sets up cross-signing and key backup by clicking through the settings. Returns the recovery key.
fn setUpThroughUi(io: std.Io, device: *Device, others: []const *Device, out: []u8) !Text {
    try press(io, device, others, "Review encryption");
    try press(io, device, others, "Set up encryption");
    try press(io, device, others, "Turn on key backup");
    const setup = &device.state.workspace.setup;
    const deadline: Deadline = .start(io);
    while (setup.new_key == null and deadline.open()) try pump(io, &.{device});
    const key = setup.new_key orelse return error.MissingRecoveryKey;
    if (key.len > out.len) return error.MissingRecoveryKey;
    const len = key.len;
    @memcpy(out[0..len], key);
    try press(io, device, others, "I saved my recovery key");
    try press(io, device, others, "Back up now");
    try press(io, device, others, "Done");
    return out[0..len];
}

fn cryptoReady(device: *Device) bool {
    return device.worker().crypto.getStatus() == .ready;
}

const InRoom = struct { device: *Device, room: Text };

fn bothJoined(in: InRoom) bool {
    const room = in.device.room(in.room) orelse return false;
    return room.encrypted and room.joined_member_count == 2;
}

const Read = struct { device: *Device, body: Text };

fn isRead(read: Read) bool {
    read.device.state.workspace.reader.dirty = true;
    const message = read.device.messageByBody(read.body) orelse return false;
    return message.encrypted and message.decrypted and read.device.tester.hasText(read.body);
}

const Flow = struct { device: *Device, id: Text, phase: Inbox.Crypto.Verification.Phase };

fn inPhase(flow: Flow) bool {
    const state = flow.device.flow(flow.id) orelse return false;
    return state.phase == flow.phase;
}

const Trusted = struct { device: *Device, event_id: Text, trust: Inbox.Crypto.Trust };

fn hasTrust(trusted: Trusted) bool {
    trusted.device.state.workspace.reader.dirty = true;
    const message = trusted.device.message(trusted.event_id) orelse return false;
    return message.trust_state == trusted.trust;
}

/// Alice creates an encrypted room, Bob joins, and both windows open it. Allocates the ID in `arena`.
fn createRoom(io: std.Io, arena: std.mem.Allocator, alice: *Device, bob: *Device, name: Text) !Text {
    const both = [_]*Device{ alice, bob };
    var created = try act(io, alice, &.{bob}, .{ .create_room = .{
        .options = .{ .name = name, .invite = &.{bob.userId()} },
        .encrypted = true,
    } });
    defer created.deinit();
    const room_id = try arena.dupe(u8, created.outcome.?.room_id);
    var joined = try act(io, bob, &.{alice}, .{ .join_room = .{ .room = room_id } });
    joined.deinit();
    try wait(io, &both, "Alice to see the joined room", InRoom{ .device = alice, .room = room_id }, bothJoined);
    try wait(io, &both, "Bob to see the joined room", InRoom{ .device = bob, .room = room_id }, bothJoined);
    for (both) |device| try device.openRoom(room_id, name);
    return room_id;
}

/// Sends a random marker from `from` and waits until both windows show it decrypted.
/// Returns the event ID that `to` read.
fn exchange(io: std.Io, gpa: std.mem.Allocator, from: *Device, to: *Device, room_id: Text, marker: *[24]u8) ![]u8 {
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    marker.* = std.fmt.bytesToHex(nonce, .lower);
    _ = from.worker().enqueueText(room_id, marker) orelse return error.EnqueueRefused;
    const both = [_]*Device{ from, to };
    try wait(io, &both, "the recipient to decrypt", Read{ .device = to, .body = marker }, isRead);
    try wait(io, &both, "the sender to decrypt", Read{ .device = from, .body = marker }, isRead);
    return gpa.dupe(u8, to.messageByBody(marker).?.event_id.?);
}

/// What the server stores for the event is ciphertext.
fn expectEncryptedOnServer(io: std.Io, gpa: std.mem.Allocator, device: *Device, room_id: Text, event_id: Text, marker: Text) !void {
    const session = &device.state.session.?;
    const bearer = try std.mem.concat(gpa, u8, &.{ "Bearer ", session.access_token });
    defer desktop.session_mod.freeSecret(gpa, bearer);
    const url = try std.fmt.allocPrint(gpa, "{s}/_matrix/client/v3/rooms/{s}/event/{s}", .{ session.base_url, room_id, event_id });
    defer gpa.free(url);
    var client = matrix.HttpClient.init(gpa, io);
    defer client.deinit();
    var response = try client.get(gpa, url, .{
        .headers = &.{.{ .name = "authorization", .value = bearer }},
        .credential_policy = .allow_loopback_http,
    });
    defer response.deinit(gpa);
    if (response.status != 200) return error.ServerReadFailed;
    var doc = try matrix.parseJson(gpa, response.body);
    defer doc.deinit();
    const kind = Inbox.string(doc.value, "type") orelse return error.ServerReadFailed;
    if (!std.mem.eql(u8, kind, "m.room.encrypted")) return error.StoredInPlaintext;
    if (std.mem.find(u8, response.body, marker) != null) return error.StoredInPlaintext;
}

/// Uploads the cross-signing keys, then replaces them. Synapse accepts the first upload of an account
/// without authentication, and asks for the password before it replaces an identity.
fn bootstrap(io: std.Io, device: *Device, others: []const *Device, password: Text) !void {
    try expectDone(io, device, others, .{ .bootstrap_cross_signing = .{} });
    var prompt = try act(io, device, others, .{ .bootstrap_cross_signing = .{ .reset = true } });
    defer prompt.deinit();
    if (prompt.outcome.? != .password_required) return error.ExpectedPasswordPrompt;
    try expectDone(io, device, others, .{ .bootstrap_cross_signing = .{ .reset = true, .password = password } });
    var status = try act(io, device, others, .cross_signing_status);
    defer status.deinit();
    if (!status.outcome.?.cross_signing.is_complete) return error.CrossSigningIncomplete;
}

/// SAS in the room, started by the request that the member list's Verify button submits.
fn verify(io: std.Io, alice: *Device, bob: *Device, room_id: Text) !void {
    const both = [_]*Device{ alice, bob };
    var request = try act(io, alice, &.{bob}, .{ .request_room_verification = .{ .user_id = bob.userId(), .room_id = room_id } });
    defer request.deinit();
    const id = request.outcome.?.verification.flow_id;

    const step = struct {
        fn run(on: *Device, other: *Device, flow_id: Text, action: Inbox.Crypto.VerificationAction) !void {
            try expectDone(on.state.io, on, &.{other}, .{ .verification_action = .{ .user_id = other.userId(), .flow_id = flow_id, .action = action } });
        }
    }.run;
    try wait(io, &both, "Bob to receive the request", Flow{ .device = bob, .id = id, .phase = .received }, inPhase);
    try step(bob, alice, id, .accept_request);
    try wait(io, &both, "Alice to see ready", Flow{ .device = alice, .id = id, .phase = .ready }, inPhase);
    try step(alice, bob, id, .start_sas);
    try wait(io, &both, "Bob to receive SAS", Flow{ .device = bob, .id = id, .phase = .start_received }, inPhase);
    try step(bob, alice, id, .accept_sas);
    try wait(io, &both, "Alice to exchange keys", Flow{ .device = alice, .id = id, .phase = .keys_exchanged }, inPhase);
    try wait(io, &both, "Bob to exchange keys", Flow{ .device = bob, .id = id, .phase = .keys_exchanged }, inPhase);

    const left = alice.flow(id).?;
    const right = bob.flow(id).?;
    const left_decimals = left.decimals orelse return error.MissingShortAuth;
    const right_decimals = right.decimals orelse return error.MissingShortAuth;
    if (!std.mem.eql(u16, &left_decimals, &right_decimals)) return error.ShortAuthMismatch;
    const left_emojis = left.emojis orelse return error.MissingShortAuth;
    const right_emojis = right.emojis orelse return error.MissingShortAuth;
    for (left_emojis, right_emojis) |x, y| if (x.index != y.index) return error.ShortAuthMismatch;

    try step(alice, bob, id, .confirm);
    try step(bob, alice, id, .confirm);
    try wait(io, &both, "Alice to finish", Flow{ .device = alice, .id = id, .phase = .done }, inPhase);
    try wait(io, &both, "Bob to finish", Flow{ .device = bob, .id = id, .phase = .done }, inPhase);
}

/// Waits, because a new signature reaches the local identity only with the next key query.
fn expectVerifiedUser(io: std.Io, device: *Device, others: []const *Device, user_id: Text, expected: bool) !void {
    const deadline: Deadline = .start(io);
    while (deadline.open()) {
        var action = try act(io, device, others, .{ .user_identity = .{ .user_id = user_id } });
        defer action.deinit();
        if (action.outcome.?.identity) |identity| if (identity.is_verified == expected) return;
        try pump(io, others);
        try pump(io, &.{device});
    }
    std.log.err("identity trust did not become {}", .{expected});
    return error.UnexpectedIdentityTrust;
}

/// Fetches older history until the timeline holds every event.
fn loadHistory(io: std.Io, device: *Device, room_id: Text, event_ids: []const Text) !void {
    const deadline: Deadline = .start(io);
    while (deadline.open()) {
        try pump(io, &.{device});
        const reader = &device.state.workspace.reader;
        const missing = for (event_ids) |id| {
            if (device.message(id) == null) break true;
        } else false;
        if (!missing) return;
        if (reader.job != null or !reader.has_server_gap) {
            reader.dirty = true;
            continue;
        }
        var action = try act(io, device, &.{}, .{ .backfill_room = .{ .room_id = room_id } });
        action.deinit();
    }
    return error.HistoryNotLoaded;
}

const History = struct { device: *Device, ids: []const Text, markers: []const Text };

fn historyDecrypted(history: History) bool {
    history.device.state.workspace.reader.dirty = true;
    for (history.ids, history.markers) |id, marker| {
        const message = history.device.message(id) orelse return false;
        if (!message.decrypted or !std.mem.eql(u8, message.body, marker)) return false;
        if (!history.device.tester.hasText(marker)) return false;
    }
    return true;
}

fn readSecret(reader: *std.Io.Reader, out: *[128]u8) !Text {
    const line = try reader.takeDelimiterExclusive('\n');
    reader.toss(1);
    if (line.len == 0 or line.len > out.len) return error.InvalidFixture;
    @memcpy(out[0..line.len], line);
    return out[0..line.len];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or !std.mem.startsWith(u8, args[1], "http://127.0.0.1:")) return error.ExpectedLoopback;
    const server = args[1];
    var stdin_buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &stdin_buf);
    var stdin = std.Io.File.stdin().reader(io, &stdin_buf);
    var alice_buf: [128]u8 = undefined;
    var bob_buf: [128]u8 = undefined;
    defer std.crypto.secureZero(u8, &alice_buf);
    defer std.crypto.secureZero(u8, &bob_buf);
    const alice_password = try readSecret(&stdin.interface, &alice_buf);
    const bob_password = try readSecret(&stdin.interface, &bob_buf);

    const base = init.environ_map.get("ZATRIX_TEST_ROOT") orelse return error.MissingTestDirectory;
    const arena = init.arena.allocator();
    var roots: [3]Text = undefined;
    for (&roots, [_]Text{ "alice", "bob", "alice-second" }) |*root, name| {
        root.* = try std.fs.path.join(arena, &.{ base, "crypto", name });
        try std.Io.Dir.cwd().createDirPath(io, root.*);
    }
    var fakes: [3]desktop.SecretStore.Fake = @splat(.{});
    defer for (&fakes) |*fake| fake.deinit();

    var markers: [2][24]u8 = undefined;
    const expected = [_]Text{ &markers[0], &markers[1] };
    var event_ids: [2]Text = undefined;
    var recovery_buf: [128]u8 = undefined;
    defer std.crypto.secureZero(u8, &recovery_buf);
    var recovery_key: Text = "";
    var room_id: Text = "";

    {
        var alice = try Device.open(init, roots[0], &fakes[0]);
        defer alice.close(gpa);
        var bob = try Device.open(init, roots[1], &fakes[1]);
        defer bob.close(gpa);
        try alice.signIn(server, "alice", alice_password);
        try bob.signIn(server, "bob", bob_password);
        const both = [_]*Device{ alice, bob };
        try wait(io, &both, "Alice's crypto store", alice, cryptoReady);
        try wait(io, &both, "Bob's crypto store", bob, cryptoReady);

        // 1. Encrypted room, invite and join.
        room_id = try createRoom(io, arena, alice, bob, room_name);
        std.log.info("step 1 passed: encrypted room, invite and join", .{});

        // 2. Messages both ways, ciphertext on the server.
        for ([_][2]*Device{ .{ alice, bob }, .{ bob, alice } }, &markers, &event_ids) |pair, *marker, *event_id| {
            const id = try exchange(io, gpa, pair[0], pair[1], room_id, marker);
            defer gpa.free(id);
            event_id.* = try arena.dupe(u8, id);
            try expectEncryptedOnServer(io, gpa, pair[0], room_id, id, marker);
        }
        std.log.info("step 2 passed: both decrypt and render, server stores m.room.encrypted", .{});

        // 3. Cross-signing and key backup.
        recovery_key = try setUpThroughUi(io, alice, &.{bob}, &recovery_buf);
        try bootstrap(io, bob, &.{alice}, bob_password);
        try expectDone(io, alice, &.{bob}, .back_up_room_keys);
        {
            var status = try act(io, alice, &.{bob}, .backup_status);
            defer status.deinit();
            const backup = status.outcome.?.backup;
            // One room key per sender.
            if (backup.version == null or backup.total < 2 or backup.backed_up != backup.total) return error.KeysNotBackedUp;
        }
        std.log.info("step 3 passed: cross-signing and key backup", .{});

        // 5. A second device reads the history only after recovery. It runs before SAS, because the
        // SDK records no history gap for a room it sees for the first time: whatever the first sync
        // leaves out cannot be loaded, and the verification events would push the messages out.
        {
            var second = try Device.open(init, roots[2], &fakes[2]);
            defer second.close(gpa);
            try second.signIn(server, "alice", alice_password);
            try wait(io, &.{second}, "the second crypto store", second, cryptoReady);
            try second.openRoom(room_id, room_name);
            try loadHistory(io, second, room_id, &event_ids);
            for (event_ids, expected) |id, marker| {
                const message = second.message(id).?;
                if (!message.encrypted or message.decrypted or message.decrypt_error == null) return error.ReadWithoutKeys;
                if (second.tester.hasText(marker)) return error.ReadWithoutKeys;
            }
            if (!second.tester.hasText("Unable to decrypt")) return error.ExpectedDecryptWarning;
            {
                var recovered = try act(io, second, &.{}, .{ .recover = .{ .recovery_key = recovery_key } });
                defer recovered.deinit();
                const result = switch (recovered.outcome.?) {
                    .recovered => |value| value,
                    else => return error.RecoveryFailed,
                };
                if (result.backup != .recovered or result.cross_signing != .recovered) return error.RecoveryFailed;
                if (result.keys.imported < 2 or result.keys.failed != 0) return error.RecoveryFailed;
            }
            try wait(io, &.{second}, "the recovered history", History{ .device = second, .ids = &event_ids, .markers = &expected }, historyDecrypted);
            for (event_ids) |id| if (second.message(id).?.trust_state != .unauthenticated_key) return error.UnexpectedBackupTrust;
            std.log.info("step 5 passed: unreadable before recovery, readable and rendered after", .{});
        }

        // 4. SAS, and the trust of Bob's message changes.
        try expectVerifiedUser(io, alice, &.{bob}, bob.userId(), false);
        try wait(io, &both, "Bob's message to be unverified", Trusted{ .device = alice, .event_id = event_ids[1], .trust = .unverified_identity }, hasTrust);
        if (!alice.tester.hasText("Unverified")) return error.ExpectedUnverifiedChip;
        try verify(io, alice, bob, room_id);
        try expectVerifiedUser(io, alice, &.{bob}, bob.userId(), true);
        try expectVerifiedUser(io, bob, &.{alice}, alice.userId(), true);
        // The crypto backend fixes the sender's trust when a room key arrives and does not raise
        // `unverified_identity` later, so earlier messages keep their warning. A key received after the
        // verification shows the change.
        alice.state.workspace.reader.dirty = true;
        try pump(io, &both);
        std.log.info("message sent before the verification is now: {t}", .{alice.message(event_ids[1]).?.trust_state});
        const verified_room = try createRoom(io, arena, alice, bob, "Verified probe");
        var marker: [24]u8 = undefined;
        for ([_][2]*Device{ .{ bob, alice }, .{ alice, bob } }) |pair| {
            const id = try exchange(io, gpa, pair[0], pair[1], verified_room, &marker);
            defer gpa.free(id);
            try wait(io, &both, "a new message to be verified", Trusted{ .device = pair[1], .event_id = id, .trust = .verified }, hasTrust);
        }
        if (alice.tester.hasText("Unverified")) return error.UnexpectedUnverifiedChip;
        std.log.info("step 4 passed: equal emoji and decimals, identities and new messages verified", .{});
    }

    // 6. Both devices of Alice restart from their stored state.
    for ([_]usize{ 0, 2 }) |index| {
        var device = try Device.open(init, roots[index], &fakes[index]);
        defer device.close(gpa);
        if (device.state.session == null) return error.ExpectedRestoredSession;
        try wait(io, &.{device}, "the restored crypto store", device, cryptoReady);
        try device.openRoom(room_id, room_name);
        try loadHistory(io, device, room_id, &event_ids);
        try wait(io, &.{device}, "the history after restart", History{ .device = device, .ids = &event_ids, .markers = &expected }, historyDecrypted);
    }
    std.log.info("step 6 passed: both devices read the history after a restart", .{});
}
