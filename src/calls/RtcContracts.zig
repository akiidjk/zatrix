//! What the call rooms use of the SDK and of the media layer of the 1:1 calls, in one place, and what the SDK
//! does not export. Has an SFU in memory for the tests too.
const std = @import("std");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Allocator = std.mem.Allocator;
const HttpClient = matrix.HttpClient;
const Session = matrix.auth.Session;
const rooms = matrix.rooms;
const Text = []const u8;

/// What a list of rooms tells about the call in one of them.
pub const RtcSummary = struct {
    /// Users, not devices. Null while nobody told, which is not the same as an empty room.
    participant_count: ?u32 = null,
    device_count: u32 = 0,
    joined_locally: bool = false,
    has_screen_share: bool = false,
};

/// Zeroes what it frees, so the copies that a JSON parser makes of a token do not outlive it.
pub const Wiping = struct {
    child: Allocator,

    pub fn allocator(self: *Wiping) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret);
    }

    // Shrinking would leave the tail behind, so callers have to copy and free.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return len >= memory.len and self.child.rawResize(memory, alignment, len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        self.child.rawFree(memory, alignment, ret);
    }
};

pub fn freeSecret(allocator: Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

/// What the SDK knows too but does not export.
pub const names = struct {
    pub const legacy_member_type = "org.matrix.msc3401.call.member";
    pub const member_type = "m.rtc.member";
    pub const slot_type = "m.rtc.slot";
    pub const application = "m.call";
    /// The one call of a room.
    pub const room_slot = application ++ "#ROOM";
    /// How long a legacy membership lasts that does not say so.
    pub const default_legacy_expires_ms = 4 * std.time.ms_per_hour;
};

// SDK

pub const Error = rooms.Error;

/// One authenticated request to the homeserver of `session`, without redirects or retries.
fn send(http: *HttpClient, allocator: Allocator, response_allocator: Allocator, session: *const Session, method: enum { get, post, put }, path: Text, body: Text, options: rooms.Options) Error!union(enum) { ok: HttpClient.Response, failed: rooms.Failure } {
    const url = try std.mem.concat(allocator, u8, &.{ session.base_url, path });
    defer allocator.free(url);
    const bearer = try std.mem.concat(allocator, u8, &.{ "Bearer ", session.access_token });
    defer freeSecret(allocator, bearer);
    const headers: []const HttpClient.Header = &.{.{ .name = "authorization", .value = bearer }};
    const policy: HttpClient.CredentialPolicy = switch (session.scheme_policy) {
        .https_only => .https_only,
        .allow_loopback_http => .allow_loopback_http,
    };
    const post: HttpClient.PostOptions = .{ .content_type = HttpClient.json_content_type, .max_body_bytes = options.max_body_bytes, .timeout = options.timeout, .headers = headers, .credential_policy = policy };
    var response = (switch (method) {
        .get => http.get(response_allocator, url, .{ .max_body_bytes = options.max_body_bytes, .timeout = options.timeout, .headers = headers, .credential_policy = policy }),
        .post => http.post(response_allocator, url, body, post),
        .put => http.put(response_allocator, url, body, post),
    }) catch |err| return switch (err) {
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| e,
        error.ResponseTooLarge => .{ .failed = .response_too_large },
        else => .{ .failed = .{ .transport = matrix.errors.map(err) } },
    };
    if (response.status == 200) return .{ .ok = response };
    defer response.deinit(response_allocator);
    return .{ .failed = try matrix.errors.statusFailure(rooms.Failure, allocator, response) };
}

fn escaped(raw: Text) std.fmt.Alt(std.Uri.Component, std.Uri.Component.formatEscaped) {
    return std.fmt.alt(std.Uri.Component{ .raw = raw }, .formatEscaped);
}

pub const openid = matrix.openid;
pub const rtc = matrix.rtc;
pub const delayed_events = matrix.delayed_events;

pub const sticky = struct {
    /// Only for rooms without encryption. `matrix.send.sendEvent` needs the `SyncClient`, which the worker of
    /// the actions does not have.
    pub fn sendEvent(http: *HttpClient, allocator: Allocator, session: *const Session, mode: delayed_events.Mode, room_id: Text, event_type: Text, transaction_id: Text, content_json: Text, duration_ms: u64) Error!rooms.Outcome {
        const path = try std.fmt.allocPrint(allocator, "/_matrix/client/v3/rooms/{f}/send/{f}/{f}?{s}={d}", .{ escaped(room_id), escaped(event_type), escaped(transaction_id), if (mode == .stable) "sticky_duration_ms" else "org.matrix.msc4354.sticky_duration_ms", duration_ms });
        defer allocator.free(path);
        switch (try send(http, allocator, allocator, session, .put, path, content_json, .{})) {
            .ok => |ok| {
                var response = ok;
                response.deinit(allocator);
                return .done;
            },
            .failed => |failure| return .{ .failed = failure },
        }
    }
};

// Media

pub const FrameSlot = @import("FrameMailbox.zig").Slot;
pub const FrameLease = MediaEngine.FrameLease;
pub const MediaEngine = @import("MediaEngine.zig");

pub const VideoTile = struct {
    /// Draws the picture as large as it fits. False if its numbers do not add up.
    pub fn draw(c: *ui.Context, frame: FrameLease, box: ui.Size) bool {
        const row = std.math.mul(u32, frame.width, 4) catch return false;
        const bytes = std.math.mul(usize, frame.stride, frame.height) catch return false;
        if (frame.width == 0 or frame.height == 0 or frame.stride < row or frame.bgra.len < bytes) return false;
        const w: f32 = @floatFromInt(frame.width);
        const h: f32 = @floatFromInt(frame.height);
        const scale = @min(box.w / w, box.h / h);
        ui.texture(c, .{ .width = .{ .px = @max(1, w * scale) }, .height = .{ .px = @max(1, h * scale) } }, .{ .width = frame.width, .height = frame.height, .stride = frame.stride, .bgra = frame.bgra }, .{ 0, 0, 1, 1 }, 1);
        return true;
    }
};

/// An SFU in memory, for the tests: no sockets, no devices and no clock. It says only what a test queues.
pub const FakeSfuEngine = struct {
    allocator: Allocator,
    commands: std.ArrayList(Seen) = .empty,
    events: std.ArrayList(MediaEngine.Event) = .empty,
    /// Every participant and kind it was asked to send, as `kind:participant`.
    subscribed: std.StringArrayHashMapUnmanaged(void) = .empty,
    enabled: std.EnumSet(MediaEngine.TrackKind) = .empty,
    sharing: bool = false,
    previewing: bool = false,
    connected: ?MediaEngine.SessionId = null,
    url: []u8 = &.{},
    token: []u8 = &.{},
    pixels: [4 * 4 * 4]u8 = @splat(0x80),
    slots: [32]FrameSlot = @splat(std.mem.zeroes(FrameSlot)),
    /// Answers the next command.
    fault: ?MediaEngine.Error = null,

    pub const Seen = std.meta.Tag(MediaEngine.Command);

    pub fn deinit(self: *FakeSfuEngine) void {
        self.drop();
        self.commands.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.subscribed.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn engine(self: *FakeSfuEngine) MediaEngine {
        return .{ .ctx = self, .vtable = &.{ .submit = submit, .drain = drain, .acquire = acquire, .shutdown = shutdown } };
    }

    /// For `Controller.Opener`.
    pub fn open(ctx: *anyopaque, _: std.Io, _: MediaEngine.Wake) ?MediaEngine {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        return self.engine();
    }

    pub fn count(self: *const FakeSfuEngine, kind: Seen) usize {
        return std.mem.countScalar(Seen, self.commands.items, kind);
    }

    /// The texts have to stay until the event was handled.
    pub fn say(self: *FakeSfuEngine, event: MediaEngine.Event) !void {
        try self.events.append(self.allocator, event);
    }

    pub fn sends(self: *const FakeSfuEngine, participant: Text, kind: MediaEngine.TrackKind) bool {
        var buffer: [512]u8 = undefined;
        return self.subscribed.contains(std.fmt.bufPrint(&buffer, "{t}:{s}", .{ kind, participant }) catch return false);
    }

    /// Pictures that somebody still holds.
    pub fn leases(self: *const FakeSfuEngine) usize {
        var held: usize = 0;
        for (&self.slots) |*slot| held += @intFromBool(slot.state.load(.monotonic) != 0);
        return held;
    }

    fn drop(self: *FakeSfuEngine) void {
        freeSecret(self.allocator, self.token);
        self.allocator.free(self.url);
        self.token = &.{};
        self.url = &.{};
        self.connected = null;
        self.enabled = .empty;
        self.sharing = false;
        for (self.subscribed.keys()) |key| self.allocator.free(key);
        self.subscribed.clearRetainingCapacity();
    }

    fn submit(ctx: *anyopaque, command: MediaEngine.Command) MediaEngine.Error!void {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        if (self.fault) |fault| {
            self.fault = null;
            return fault;
        }
        try self.commands.append(self.allocator, command);
        switch (command) {
            .preview => |preview| self.previewing = preview.enabled,
            .connect_sfu => |connect| {
                self.drop();
                self.url = try self.allocator.dupe(u8, connect.url);
                self.token = try self.allocator.dupe(u8, connect.token);
                self.connected = connect.session;
            },
            .disconnect_sfu, .close => self.drop(),
            .set_enabled => |set| self.enabled.setPresent(set.kind, set.enabled),
            .start_share => self.sharing = true,
            .stop_share => self.sharing = false,
            .set_subscription => |set| {
                const key = try std.fmt.allocPrint(self.allocator, "{t}:{s}", .{ set.kind, set.participant });
                if (self.subscribed.fetchSwapRemove(key)) |old| self.allocator.free(old.key);
                if (set.subscribed) return self.subscribed.put(self.allocator, key, {});
                self.allocator.free(key);
            },
            else => {},
        }
    }

    fn drain(ctx: *anyopaque, events: []MediaEngine.Event) usize {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        const n = @min(events.len, self.events.items.len);
        @memcpy(events[0..n], self.events.items[0..n]);
        self.events.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    /// One picture for each track, until the last one is given back.
    fn acquire(ctx: *anyopaque, track: MediaEngine.TrackId) ?FrameLease {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        const slot = &self.slots[@intCast(track % self.slots.len)];
        if (slot.state.cmpxchgStrong(0, 3, .acq_rel, .monotonic) != null) return null;
        slot.generation += 1;
        return .{ .bgra = &self.pixels, .width = 4, .height = 4, .stride = 16, .generation = slot.generation, .slot = slot };
    }

    fn shutdown(ctx: *anyopaque, _: std.Io) void {
        const self: *FakeSfuEngine = @ptrCast(@alignCast(ctx));
        self.drop();
        self.previewing = false;
    }
};
