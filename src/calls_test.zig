//! Direct calls without a window: the state machine, two and more devices in memory, and signaling
//! through a loopback homeserver.
const std = @import("std");
const matrix = @import("matrix");
const DirectCall = @import("calls/DirectCall.zig");
const FakeEngine = @import("calls/FakeEngine.zig");
const MediaEngine = @import("calls/MediaEngine.zig");
const Inbox = @import("Inbox.zig");
const Action = Inbox.Action;
const Crypto = Inbox.Crypto;
const CallSignaling = Inbox.CallSignaling;
const TestHomeserver = @import("client/TestHomeserver.zig");
const client_tests = @import("client/tests.zig");
const Party = client_tests.Party;
const calls = matrix.calls;
const testing = std.testing;
const io = std.testing.io;
const gpa = std.heap.c_allocator;
const Text = []const u8;

const alice = "@alice:matrix.test";
const bob = "@bob:matrix.test";
const room_id = "!direct:matrix.test";
const turn_servers = [_]MediaEngine.IceServer{.{ .uris = &.{"turn:turn.example.org"}, .username = "user", .credential = "synthetic" }};

/// One device with its own engine. Only its events and its deadlines move it.
const Device = struct {
    line: *Line,
    user: Text,
    call: DirectCall,
    fake: FakeEngine = .{},
    ring: DirectCall.Ring = .none,
    rang: usize = 0,
    ended: ?DirectCall.EndReason = null,
    servers: []const MediaEngine.IceServer = &turn_servers,
    relay_only: bool = false,
    sent: usize = 0,
    hangups: usize = 0,

    /// Does what the call asks for, as the controller would.
    fn obey(self: *Device) anyerror!void {
        self.fake.now_ms = self.line.now_ms;
        const effects = try testing.allocator.dupe(DirectCall.Effect, self.call.effects.items);
        defer testing.allocator.free(effects);
        // What the effects point to is only there until the next input.
        var wants_turn = false;
        for (effects) |effect| switch (effect) {
            .fetch_turn => wants_turn = true,
            .media => |command| try self.fake.engine().submit(command),
            .signal => |content| {
                self.sent += 1;
                self.hangups += @intFromBool(content.message == .hangup);
                try self.line.post(self, content);
            },
            .ring => |ring| {
                self.ring = ring;
                self.rang += @intFromBool(ring == .incoming);
            },
            .ended => |reason| self.ended = reason,
        };
        if (wants_turn) {
            try self.call.turn(self.line.now_ms, self.servers);
            try self.obey();
        }
    }

    fn place(self: *Device, call_id: Text, video: bool) !void {
        try self.call.place(self.line.now_ms, .{ .room_id = room_id, .own_user = self.user, .peer = if (std.mem.eql(u8, self.user, alice)) bob else alice, .call_id = call_id, .video = video, .relay_only = self.relay_only });
        try self.obey();
    }

    fn accept(self: *Device, video: bool) !void {
        try testing.expect(try self.call.accept(self.line.now_ms, video));
        try self.obey();
    }

    fn hangup(self: *Device) !void {
        try self.call.hangup(self.line.now_ms);
        try self.obey();
    }

    fn receive(self: *Device, sender: Text, bytes: Text, age_ms: i64) !void {
        var doc = try matrix.parseJson(testing.allocator, bytes);
        defer doc.deinit();
        const event = try matrix.Event.fromValue(doc.value);
        const call = (try calls.Call.parse(event)).?;
        try self.call.receive(self.line.now_ms, .{ .room_id = room_id, .own_user = self.user, .sender = sender, .call = call, .age_ms = age_ms, .relay_only = self.relay_only });
        try self.obey();
    }

    fn pump(self: *Device) !bool {
        self.fake.now_ms = self.line.now_ms;
        var events: [1]MediaEngine.Event = undefined;
        if (self.fake.engine().drain(&events) == 0) return false;
        try self.call.media(self.line.now_ms, events[0]);
        try self.obey();
        return true;
    }
};

/// The room: every event reaches every device, also the one that sent it.
const Line = struct {
    now_ms: u64 = 1_000_000,
    devices: std.ArrayList(*Device) = .empty,
    mail: std.ArrayList(struct { sender: Text, bytes: []u8 }) = .empty,
    /// What was sent stays with the server for now.
    is_held: bool = false,

    fn deinit(self: *Line) void {
        for (self.devices.items) |device| {
            device.call.deinit();
            device.fake.deinit();
            testing.allocator.destroy(device);
        }
        self.devices.deinit(testing.allocator);
        for (self.mail.items) |mail| testing.allocator.free(mail.bytes);
        self.mail.deinit(testing.allocator);
    }

    fn join(self: *Line, user: Text, party: Text) !*Device {
        const device = try testing.allocator.create(Device);
        device.* = .{ .line = self, .user = user, .call = .{ .party_id = party } };
        try device.fake.start();
        try self.devices.append(testing.allocator, device);
        return device;
    }

    fn post(self: *Line, from: *Device, content: calls.Content) !void {
        const json = try calls.toJsonAlloc(testing.allocator, content);
        defer testing.allocator.free(json);
        const bytes = try std.fmt.allocPrint(testing.allocator, "{{\"type\":\"{s}\",\"sender\":\"{s}\",\"event_id\":\"$e\",\"content\":{s}}}", .{ content.eventType(), from.user, json });
        errdefer testing.allocator.free(bytes);
        try self.mail.append(testing.allocator, .{ .sender = from.user, .bytes = bytes });
    }

    /// Until nothing moves without the time.
    fn settle(self: *Line) !void {
        for (0..1000) |_| {
            var moved = false;
            for (self.devices.items) |device| while (try device.pump()) {
                moved = true;
            };
            if (!self.is_held and self.mail.items.len > 0) {
                const mail = self.mail.orderedRemove(0);
                defer testing.allocator.free(mail.bytes);
                for (self.devices.items) |device| try device.receive(mail.sender, mail.bytes, 0);
                moved = true;
            }
            if (!moved) return;
        }
        return error.NeverSettles;
    }

    fn wait(self: *Line, ms: u64) !void {
        const end = self.now_ms + ms;
        while (true) {
            try self.settle();
            // An engine that takes its time has no deadline.
            var next = @min(end, self.now_ms + 100);
            for (self.devices.items) |device| if (device.call.nextDeadline()) |at| {
                next = @min(next, @max(at, self.now_ms));
            };
            self.now_ms = next;
            for (self.devices.items) |device| {
                try device.call.tick(self.now_ms);
                try device.obey();
            }
            if (next == end) return self.settle();
        }
    }
};

fn message(comptime kind: Text, from: Text, extra: Text) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "{{\"type\":\"m.call." ++ kind ++ "\",\"content\":{{\"call_id\":\"call-m\",\"version\":\"1\",\"party_id\":\"{s}\"{s}}}}}", .{ from, extra });
}

/// Delivers an event that no device here sent.
fn deliver(device: *Device, sender: Text, comptime kind: Text, from: Text, extra: Text) !void {
    try deliverAged(device, sender, kind, from, extra, 0);
}

fn deliverAged(device: *Device, sender: Text, comptime kind: Text, from: Text, extra: Text, age_ms: i64) !void {
    const bytes = try message(kind, from, extra);
    defer testing.allocator.free(bytes);
    try device.receive(sender, bytes, age_ms);
}

const invite = ",\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"v=0 fake offer 9 microphone\"}";
const answered = ",\"answer\":{\"type\":\"answer\",\"sdp\":\"v=0 fake answer 9 microphone\"}";

test "two peers call, talk, show video and hang up" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    a.fake.link(&b.fake);
    try a.place("call-m", true);
    try testing.expectEqual(.preparing, a.call.state);
    try line.wait(1000);
    try testing.expectEqual(.outgoing_ringing, a.call.state);
    try testing.expectEqual(.outgoing, a.ring);
    try testing.expectEqual(.incoming_ringing, b.call.state);
    try testing.expect(b.ring == .incoming and b.call.video);
    try testing.expect(!b.fake.isCapturing());

    try b.accept(true);
    try line.wait(1000);
    for ([_]*Device{ a, b }) |device| {
        try testing.expectEqual(.active, device.call.state);
        try testing.expectEqual(.none, device.ring);
        // Nothing is due while a call just goes on.
        try testing.expectEqual(null, device.call.nextDeadline());
    }
    try testing.expectEqualStrings("party-b", a.call.remote_party.?);

    try testing.expect(a.fake.capture(.camera, 32, 16, 77));
    var lease = b.fake.engine().acquire(b.fake.trackOf(.camera, false).?).?;
    try testing.expect(lease.width == 32 and lease.height == 16 and lease.bgra[0] == 77);
    lease.release();

    try line.wait(60_000);
    try b.hangup();
    try line.settle();
    try testing.expectEqual(.local_hangup, b.ended.?);
    try testing.expectEqual(.remote_hangup, a.ended.?);
    try testing.expect(a.call.ended_ms.? - a.call.started_ms.? >= 60_000);
    for ([_]*Device{ a, b }) |device| {
        try testing.expect(!device.fake.isCapturing() and !device.fake.hasPixels());
        try testing.expectEqual(null, device.call.nextDeadline());
    }
}

test "two devices answer, and only the selected one stays without a hangup of the other" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const phone = try line.join(bob, "party-phone");
    const laptop = try line.join(bob, "party-laptop");
    try a.place("call-m", false);
    try line.settle();
    // Both answers are on their way before either device sees the other.
    line.is_held = true;
    try phone.accept(false);
    try laptop.accept(false);
    try line.settle();
    line.is_held = false;
    try line.wait(1000);
    try testing.expectEqual(.active, a.call.state);
    try testing.expectEqual(.active, phone.call.state);
    try testing.expectEqual(.answered_elsewhere, laptop.ended.?);
    try testing.expectEqual(0, laptop.hangups);
    try testing.expect(!laptop.fake.isCapturing());
    try testing.expectEqualStrings("party-phone", a.call.remote_party.?);
    // Late words of the other device change nothing.
    try deliver(a, bob, "hangup", "party-laptop", ",\"reason\":\"user_hangup\"");
    try testing.expectEqual(.active, a.call.state);
}

test "a device that still rings stops once another one answered" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const phone = try line.join(bob, "party-phone");
    const laptop = try line.join(bob, "party-laptop");
    try a.place("call-m", false);
    try line.settle();
    try testing.expect(phone.ring == .incoming and laptop.ring == .incoming);
    try phone.accept(false);
    try line.wait(1000);
    try testing.expectEqual(.answered_elsewhere, laptop.ended.?);
    try testing.expectEqual(0, laptop.sent);
    try testing.expectEqual(.active, a.call.state);
}

test "a rejection that comes before an answer wins on all devices" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const phone = try line.join(bob, "party-phone");
    const laptop = try line.join(bob, "party-laptop");
    try a.place("call-m", false);
    try line.settle();
    line.is_held = true;
    try phone.hangup();
    try laptop.accept(false);
    try line.settle();
    line.is_held = false;
    try line.wait(1000);
    try testing.expectEqual(.rejected, a.ended.?);
    try testing.expectEqual(.rejected, phone.ended.?);
    try testing.expectEqual(.answered_elsewhere, laptop.ended.?);
    try testing.expectEqual(0, a.hangups + laptop.hangups);
    // One that comes after the answer counts for nothing.
    try a.place("call-n", false);
    try line.settle();
    try laptop.accept(false);
    try line.wait(1000);
    try a.receive(bob, "{\"type\":\"m.call.reject\",\"content\":{\"call_id\":\"call-n\",\"version\":\"1\",\"party_id\":\"party-phone\"}}", 0);
    try testing.expectEqual(.active, a.call.state);
}

test "calls for others, of the user, of nobody and out of date do not ring" {
    var line: Line = .{};
    defer line.deinit();
    const b = try line.join(bob, "party-b");
    try deliver(b, alice, "invite", "party-a", invite ++ ",\"invitee\":\"@carol:matrix.test\"");
    try deliver(b, bob, "invite", "party-other", invite);
    try deliverAged(b, alice, "invite", "party-a", invite, 90_001);
    try deliver(b, alice, "answer", "party-a", answered);
    try deliver(b, alice, "hangup", "party-a", "");
    try testing.expectEqual(.idle, b.call.state);
    try testing.expectEqual(0, b.rang + b.sent);
    try deliver(b, alice, "invite", "party-a", invite ++ ",\"invitee\":\"" ++ bob ++ "\"");
    try testing.expectEqual(1, b.rang);
}

test "an expired invite cannot be answered, and one that nobody answers ends on both sides" {
    var line: Line = .{};
    defer line.deinit();
    const b = try line.join(bob, "party-b");
    try deliverAged(b, alice, "invite", "party-a", invite, 80_000);
    try testing.expectEqual(.incoming_ringing, b.call.state);
    // The window was asleep, so no deadline was looked at.
    line.now_ms += 10_000;
    try testing.expect(!try b.call.accept(line.now_ms, false));
    try b.obey();
    try testing.expectEqual(.missed, b.ended.?);
    try testing.expectEqual(0, b.sent);

    const a = try line.join(alice, "party-a");
    try a.place("call-n", false);
    try line.wait(100_000);
    try testing.expectEqual(.invite_timeout, a.ended.?);
    try testing.expectEqual(.missed, b.ended.?);
    try testing.expectEqual(2, b.rang);
}

test "candidates before the answer are kept for each party, and only so many" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    try a.place("call-m", false);
    try line.settle();
    const early = ",\"candidates\":[{\"candidate\":\"candidate:9\",\"sdpMid\":\"0\"}]";
    for (0..3) |_| try deliver(a, bob, "candidates", "party-other", early);
    for (0..2) |_| try deliver(a, bob, "candidates", "party-b", early);
    // Not from the callee.
    try deliver(a, "@mallory:matrix.test", "candidates", "party-b", early);
    try testing.expectEqual(0, a.fake.count(.remote_candidate));
    try deliver(a, bob, "answer", "party-b", answered);
    try testing.expectEqual(2, a.fake.count(.remote_candidate));
    try deliver(a, bob, "candidates", "party-other", early);
    try testing.expectEqual(2, a.fake.count(.remote_candidate));
    try deliver(a, bob, "candidates", "party-b", early);
    try testing.expectEqual(3, a.fake.count(.remote_candidate));

    const b = try line.join(bob, "party-b");
    try deliver(b, alice, "invite", "party-a", invite);
    for (0..500) |_| try deliver(b, alice, "candidates", "party-a", early);
    try b.accept(false);
    try testing.expectEqual(128, b.fake.count(.remote_candidate));
}

test "glare while preparing takes the incoming call, and later the lesser ID stays" {
    {
        var line: Line = .{};
        defer line.deinit();
        const a = try line.join(alice, "party-a");
        const b = try line.join(bob, "party-b");
        // The user still allows the microphone when the other call comes.
        b.fake.latency_ms = 500;
        try b.place("call-a", false);
        try a.place("call-z", false);
        try line.settle();
        try testing.expectEqual(.glare, b.ended.?);
        try testing.expectEqual(0, b.hangups + b.rang);
        try line.wait(3000);
        try testing.expect(a.call.state == .active and b.call.state == .active);
        try testing.expectEqualStrings("call-z", b.call.call_id);
    }
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    line.is_held = true;
    try a.place("call-1", false);
    try b.place("call-2", false);
    try line.settle();
    try testing.expect(a.call.state == .outgoing_ringing and b.call.state == .outgoing_ringing);
    line.is_held = false;
    try line.wait(1000);
    for ([_]*Device{ a, b }) |device| {
        try testing.expectEqual(.active, device.call.state);
        try testing.expectEqualStrings("call-1", device.call.call_id);
        try testing.expectEqual(0, device.rang);
    }
    try testing.expectEqual(null, a.ended);
}

test "when both sides negotiate at once the callee rolls back, and both changes arrive" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    try a.place("call-m", false);
    try line.settle();
    try b.accept(false);
    try line.wait(1000);
    const offers = a.fake.count(.create_offer);
    line.is_held = true;
    for ([_]*Device{ a, b }) |device| {
        try device.call.setCamera(true);
        try device.obey();
    }
    try line.settle();
    try testing.expect(a.call.offer_until != null and b.call.offer_until != null);
    line.is_held = false;
    try line.wait(1000);
    for ([_]*Device{ a, b }) |device| {
        try testing.expectEqual(.active, device.call.state);
        try testing.expect(device.fake.trackOf(.camera, false) != null);
        try testing.expectEqual(null, device.call.offer_until);
    }
    try testing.expectEqual(offers + 1, a.fake.count(.create_offer));
    try testing.expectEqual(2, b.fake.count(.create_offer));
}

test "relay-only calls need a relay" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    a.relay_only = true;
    for ([_][]const MediaEngine.IceServer{ &.{}, &.{.{ .uris = &.{"stun:stun.example.org"} }} }) |servers| {
        a.servers = servers;
        try a.place("call-m", false);
        try testing.expectEqual(.connection_failed, a.ended.?);
    }
    try testing.expectEqual(0, a.fake.log.items.len + a.sent);
    // The callee says so, as the other side would wait.
    try deliver(a, bob, "invite", "party-b", invite);
    try a.accept(false);
    try testing.expectEqual(.connection_failed, a.ended.?);
    try testing.expectEqual(1, a.sent);
    a.servers = &turn_servers;
    try a.place("call-n", false);
    try testing.expect(a.fake.session.?.relay_only);
}

test "a held call goes on as muted as it was" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    try a.place("call-m", false);
    try line.settle();
    try b.accept(false);
    try line.wait(1000);
    try a.call.setMuted(true);
    try a.obey();
    try a.call.setHeld(true);
    try a.obey();
    try line.wait(1000);
    try testing.expectEqual(.held, a.call.state);
    try testing.expect(a.fake.session.?.held and b.call.remote_muted);
    try a.call.setHeld(false);
    try a.obey();
    try line.wait(1000);
    try testing.expectEqual(.active, a.call.state);
    try testing.expect(a.call.muted and !a.fake.session.?.held and b.call.remote_muted);
    // Nothing turned the microphone on again.
    try testing.expectEqual(1, a.fake.count(.set_enabled));
    try a.call.setMuted(false);
    try a.obey();
    try line.wait(1000);
    try testing.expect(!b.call.remote_muted);
}

test "a voice call is never answered with pictures, and gets them later with a new offer" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    try a.place("call-m", false);
    try line.settle();
    try b.accept(true);
    try testing.expect(!b.call.camera_on and !b.fake.session.?.camera and !b.fake.session.?.video);
    try line.wait(1000);
    try testing.expectEqual(.active, b.call.state);
    try testing.expectEqual(0, b.fake.count(.create_offer));
    try b.call.setCamera(true);
    try b.obey();
    try line.wait(1000);
    try testing.expectEqual(1, b.fake.count(.create_offer));
    try testing.expect(b.fake.session.?.camera and a.fake.trackOf(.camera, false) != null);
}

test "without a camera the call goes on, and without a microphone it does not" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    b.fake.faults.denied = .initOne(.camera);
    try a.place("call-m", true);
    try line.settle();
    try b.accept(true);
    try line.wait(1000);
    try testing.expectEqual(.active, b.call.state);
    try testing.expect(!b.call.camera_on and a.call.remote_camera_off);
    try b.hangup();
    try line.settle();

    b.fake.faults.denied = .initOne(.microphone);
    try a.place("call-n", false);
    try line.settle();
    try b.accept(false);
    try line.wait(1000);
    try testing.expectEqual(.media_failed, b.ended.?);
    try testing.expectEqual(.rejected, a.ended.?);
}

test "a shared screen that stops is gone at once" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    a.fake.link(&b.fake);
    try a.place("call-m", false);
    try line.settle();
    try b.accept(false);
    try line.wait(1000);
    try a.call.setSharing(true);
    try a.obey();
    try line.wait(1000);
    try testing.expect(b.fake.trackOf(.screen, false) != null);
    try testing.expect(a.fake.capture(.screen, 64, 64, 5));
    try a.call.setSharing(false);
    try a.obey();
    // Before anything comes back from the peer.
    try testing.expectEqual(null, a.fake.trackOf(.screen, true));
    try testing.expect(!a.fake.hasPixels());
    try line.wait(1000);
    try testing.expectEqual(null, b.fake.trackOf(.screen, false));
    try testing.expectEqual(.active, a.call.state);
}

test "what the peer says about its streams decides which video is the screen" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    try a.place("call-m", false);
    try line.settle();
    try b.accept(false);
    try line.wait(1000);
    const meta = ",\"sdp_stream_metadata\":{\"cam\":{\"purpose\":\"m.usermedia\",\"video_muted\":false}";
    try deliver(a, bob, "sdp_stream_metadata_changed", "party-b", meta ++ "}");
    try testing.expect(a.call.remote_screen_off);
    try testing.expectEqual(.screen, a.call.kindOf("unknown", .screen));
    try deliver(a, bob, "sdp_stream_metadata_changed", "party-b", meta ++ ",\"desk\":{\"purpose\":\"m.screenshare\"}}");
    try testing.expect(!a.call.remote_screen_off and !a.call.remote_camera_off);
    // Whatever order they came in.
    try testing.expectEqual(.screen, a.call.kindOf("desk", .camera));
    try testing.expectEqual(.camera, a.call.kindOf("cam", .screen));
    try testing.expectEqual(.camera, a.call.kindOf("", .camera));
    try testing.expectEqual(.microphone, a.call.kindOf("cam", .microphone));
    // The last picture must not stay on the screen.
    try deliver(a, bob, "sdp_stream_metadata_changed", "party-b", meta ++ "}");
    try testing.expect(a.call.remote_screen_off);
}

test "a lost connection is restarted, and given up after a while" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    a.fake.faults.reorder_candidates = true;
    try a.place("call-m", false);
    try line.settle();
    try b.accept(false);
    try line.wait(1000);
    try testing.expectEqual(.active, a.call.state);
    // It comes back by itself.
    a.fake.disconnect();
    try line.wait(1000);
    try testing.expectEqual(.reconnecting, a.call.state);
    a.fake.reconnect();
    try line.wait(5000);
    try testing.expectEqual(.active, a.call.state);
    try testing.expectEqual(0, a.fake.count(.restart_ice));
    // It does not.
    a.fake.disconnect();
    try line.wait(5000);
    try testing.expectEqual(1, a.fake.count(.restart_ice));
    try testing.expectEqual(.active, a.call.state);
    // The peer is gone.
    line.is_held = true;
    a.fake.disconnect();
    try line.wait(31_000);
    try testing.expectEqual(.connection_failed, a.ended.?);
    try testing.expect(!a.fake.isCapturing());
}

test "a failed negotiation and a failed encryption end the call for good" {
    var line: Line = .{};
    defer line.deinit();
    const a = try line.join(alice, "party-a");
    const b = try line.join(bob, "party-b");
    b.fake.faults.negotiation = true;
    try a.place("call-m", false);
    try line.settle();
    try b.accept(false);
    // The engine no longer knows a session that it gave up only once it is told so.
    try line.wait(1000);
    try testing.expectEqual(.connection_failed, b.ended.?);
    try testing.expect(!a.call.isLive() and !a.fake.isCapturing());

    try a.place("call-n", false);
    const sent = a.sent;
    try a.call.signalFailed(line.now_ms, .encryption);
    try a.obey();
    try line.wait(1000);
    try testing.expectEqual(.encryption_unavailable, a.ended.?);
    try testing.expectEqual(sent, a.sent);
    try testing.expect(!a.fake.isCapturing());
}

const plain_room = client_tests.rooms[1].id;
const secret_room = client_tests.rooms[0].id;
const envelope = "\"call_id\":\"call-m\",\"version\":\"1\",\"party_id\":\"party-b\"";
const invite_content = "{" ++ envelope ++ invite ++ "}";
const hangup_content = "{" ++ envelope ++ ",\"reason\":\"user_hangup\"}";

/// Syncs until everything that the server has now was seen.
fn catchUp(device: *Party) !void {
    try device.sync(2);
}

fn received(worker: *const Inbox.Worker) usize {
    var total: usize = 0;
    for (worker.calls.items) |batch| total += batch.items.len;
    return total;
}

test "only a live invite rings: not history, not a call that is over, not one of an ignored user" {
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    try hub.receive(plain_room, bob, "m.call.invite", invite_content);
    var a: Party = undefined;
    try client_tests.startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    try testing.expectEqual(0, received(&a.worker));

    // Both events come with one sync, as after a moment without a connection.
    {
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        const arena = hub.arena.allocator();
        for ([_][2]Text{ .{ "m.call.invite", invite_content }, .{ "m.call.candidates", "{" ++ envelope ++ ",\"candidates\":[]}" }, .{ "m.call.hangup", hangup_content } }) |event| {
            const id = try std.fmt.allocPrint(arena, "$batch{d}", .{hub.events.items.len});
            try hub.events.append(arena, .{ .room = plain_room, .transaction_id = id, .value = (try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, "{{\"type\":\"{s}\",\"sender\":\"" ++ bob ++ "\",\"event_id\":\"{s}\",\"origin_server_ts\":1,\"content\":{s}}}", .{ event[0], id, event[1] }), .{})) });
        }
    }
    try catchUp(&a);
    try testing.expectEqual(0, received(&a.worker));

    // Words without encryption in an encrypted room count for nothing.
    try hub.receive(secret_room, bob, "m.call.invite", invite_content);
    try catchUp(&a);
    try testing.expectEqual(0, received(&a.worker));

    try hub.receive(plain_room, bob, "m.call.invite", invite_content);
    try catchUp(&a);
    try testing.expectEqual(1, received(&a.worker));
    const incoming = a.worker.calls.items[0].items[0];
    try testing.expect(incoming.call.body == .invite);
    try testing.expectEqualStrings(bob, incoming.sender);
    // It is no message either.
    try testing.expectEqual(0, a.worker.notices.items.len);

    try a.expectOutcome(.{ .set_ignored_user = .{ .user_id = bob, .ignored = true } }, .done);
    try catchUp(&a);
    try hub.receive(plain_room, bob, "m.call.invite", invite_content);
    try catchUp(&a);
    try testing.expectEqual(1, received(&a.worker));
}

test "an invite that could not be saved does not ring" {
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try client_tests.startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    try a.tmp.dir.rename("zatrix", a.tmp.dir, "gone", io);
    try a.tmp.dir.writeFile(io, .{ .sub_path = "zatrix", .data = "" });
    try hub.receive(plain_room, bob, "m.call.invite", invite_content);
    for (0..4000) |_| {
        a.poll();
        if (a.worker.storage_failed) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(a.worker.storage_failed);
    try testing.expectEqual(0, received(&a.worker));
}

const own_invite: calls.Content = .{ .call_id = "call-own", .party_id = "party-a", .message = .{ .invite = .{ .offer = .{ .type = "offer", .sdp = "SYNTHETIC-SDP" }, .lifetime_ms = 90_000, .invitee = bob } } };

test "an encrypted room never gets a call event in plaintext" {
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    var a: Party = undefined;
    var b: Party = undefined;
    try client_tests.startAll(&hub, &.{ .{ &a, alice, "A" }, .{ &b, bob, "B" } });
    defer a.deinit();
    defer b.deinit();
    try a.sync(1);
    try b.sync(1);
    try a.sync(2);
    // Nobody knows whether this room is encrypted.
    _ = try a.expectFailure(.{ .send_call = .{ .room_id = "!unknown:matrix.test", .content = own_invite } }, .encryption_unknown);
    const request: Action.Request = .{ .send_call = .{ .room_id = secret_room, .content = own_invite } };
    if (!Crypto.enabled) {
        const failure = try a.expectFailure(request, .crypto_disabled);
        try testing.expect(CallSignaling.isEncryptionFailure(failure.kind));
        try testing.expectEqual(0, hub.count("/send/"));
    } else {
        // The keys are not open.
        a.worker.crypto.status.store(.failed, .release);
        _ = try a.expectFailure(request, .crypto_unavailable);
        try testing.expectEqual(0, hub.count("/send/"));
        a.worker.crypto.status.store(.ready, .release);
        // What the server had already may ring only once it is decrypted and saved.
        try a.expectOutcome(request, .sent);
        try testing.expectEqual(0, hub.count("/send/m.call."));
        for (0..20) |_| {
            if (received(&b.worker) > 0) break;
            try b.sync(1);
        }
        try testing.expectEqual(1, received(&b.worker));
        try testing.expectEqualStrings("SYNTHETIC-SDP", b.worker.calls.items[0].items[0].call.body.invite.offer.sdp);
        try testing.expect(!try b.diskContains("SYNTHETIC-SDP"));
    }
    try hub.expectNeverReceived("SYNTHETIC-SDP");
}

test "signaling goes before what waits, once each, and the relay is asked for" {
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    var a: Party = undefined;
    try client_tests.startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    for ([_]bool{ true, false }) |typing| _ = a.worker.setTyping(plain_room, typing).?;
    _ = a.worker.submit(.{ .send_call = .{ .room_id = plain_room, .content = own_invite } }).?;
    _ = a.worker.submit(.{ .send_call = .{ .room_id = plain_room, .content = .{ .call_id = "call-own", .party_id = "party-a", .message = .{ .hangup = .user_hangup } } } }).?;
    const queue = a.worker.actions.items;
    try testing.expect(queue[0].request.send_call.content.message == .invite and queue[1].request.send_call.content.message == .hangup);
    try testing.expect(queue[2].request == .set_typing and queue[3].request == .set_typing);
    // The first answer is lost.
    hub.fault = .{ .match = "/send/m.call.invite/", .status = "502 Bad Gateway", .after = true };
    for (0..4000) |_| {
        a.poll();
        if (a.worker.completed_actions.items.len == 4) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(2, hub.count("/send/m.call.invite/"));
    try testing.expectEqual(2, hub.events.items.len);

    try testing.expectEqual(0, (try turnOf(&a)).servers.len);
    hub.turn_server = "{\"username\":\"1:user\",\"password\":\"synthetic\",\"uris\":[\"turn:turn.example.org?transport=udp\",\"http://example.org\"],\"ttl\":86400}";
    const turn = try turnOf(&a);
    try testing.expect(DirectCall.hasRelay(turn.servers) and turn.servers[0].uris.len == 1);
    try testing.expectEqual(86_400_000, turn.ttl_ms);
}

var turn_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn turnOf(device: *Party) !CallSignaling.Turn {
    var action = try device.act(.get_turn);
    defer action.deinit();
    return Action.clone(turn_arena.allocator(), action.outcome.?.turn);
}

test "the timeline has one card per call, without what the call was made of" {
    var hub: TestHomeserver = undefined;
    try hub.start(&client_tests.rooms);
    defer hub.deinit();
    const now = std.Io.Clock.real.now(io).toMilliseconds();
    const Step = struct { Text, Text, Text };
    const reply_content = "\"answer\":{\"type\":\"answer\",\"sdp\":\"SYNTHETIC-SDP\"}";
    const lists = [_]struct { Text, []const Step }{
        .{ "ended", &.{ .{ bob, "invite", "" }, .{ alice, "candidates", "\"candidates\":[{\"candidate\":\"SYNTHETIC-SDP\",\"sdpMid\":\"0\"}]" }, .{ alice, "answer", reply_content }, .{ bob, "select_answer", "\"selected_party_id\":\"p\"" }, .{ bob, "hangup", "\"reason\":\"user_hangup\"" } } },
        .{ "declined", &.{ .{ alice, "invite", "" }, .{ bob, "reject", "" }, .{ bob, "answer", reply_content } } },
        .{ "missed", &.{ .{ bob, "invite", "" }, .{ bob, "hangup", "\"reason\":\"invite_timeout\"" } } },
        .{ "unanswered", &.{ .{ alice, "invite", "" }, .{ alice, "hangup", "\"reason\":\"invite_timeout\"" } } },
        .{ "failed", &.{ .{ bob, "invite", "" }, .{ alice, "answer", reply_content }, .{ bob, "hangup", "\"reason\":\"ice_failed\"" } } },
        .{ "open", &.{.{ bob, "invite", "" }} },
    };
    for (lists) |list| for (list[1], 0..) |step, index| {
        var buffer: [512]u8 = undefined;
        const is_invite = std.mem.eql(u8, step[1], "invite");
        const extra = if (is_invite) "\"lifetime\":90000,\"offer\":{\"type\":\"offer\",\"sdp\":\"m=video SYNTHETIC-SDP\"}" else if (step[2].len == 0) "\"x\":1" else step[2];
        const body = try std.fmt.bufPrint(&buffer, "{{\"call_id\":\"{s}\",\"version\":\"1\",\"party_id\":\"p\",{s}}}", .{ list[0], extra });
        var kind: [32]u8 = undefined;
        try hub.receiveAt(now + @as(i64, @intCast(index)) * 10_000, plain_room, step[0], try hub.arena.allocator().dupe(u8, try std.fmt.bufPrint(&kind, "m.call.{s}", .{step[1]})), try hub.arena.allocator().dupe(u8, body));
    };
    // The hangup of a call whose beginning nobody has.
    try hub.receive(plain_room, bob, "m.call.hangup", hangup_content);
    var a: Party = undefined;
    try client_tests.startAll(&hub, &.{.{ &a, alice, "A" }});
    defer a.deinit();
    try a.sync(1);
    var reader = try a.read(plain_room, .all);
    defer reader.deinit(io);
    const messages = reader.messages.items;
    try testing.expectEqual(lists.len, messages.len);
    for (messages, lists) |m, list| {
        try testing.expectEqualStrings(list[0], @tagName(m.call.?.status));
        try testing.expect(m.call.?.video and !m.isStored());
        try testing.expectEqual(std.mem.eql(u8, list[1][0][0], alice), m.call.?.is_outgoing);
        try testing.expect(std.mem.find(u8, m.body, "SYNTHETIC") == null);
        // The JSON of the event has a place for it, but not the text.
        var source = try a.act(.{ .event_source = .{ .room_id = plain_room, .event_id = m.event_id.?, .position = m.position.? } });
        defer source.deinit();
        const shown = try source.outcome.?.source.copy(source.arena.allocator());
        try testing.expect(std.mem.find(u8, shown, "SYNTHETIC") == null and std.mem.find(u8, shown, "m.call.invite") != null);
    }
    try testing.expectEqual(20_000 + 10_000, messages[0].call.?.duration_ms.? + 10_000);
    try testing.expectEqualStrings("Video call: Ended, 0:20", messages[0].body);
}
