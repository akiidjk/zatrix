//! Media transfers beside the sync loop, and the disk cache of a device.
//!
//! The cache holds plain media as received and encrypted media only as verified ciphertext.
//! Decrypted media stays in the memory of its action, unless the user saves it to a file.
const std = @import("std");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const Inbox = @import("../Inbox.zig");
const Action = @import("Action.zig");
const Crypto = @import("Crypto.zig");
const Media = @This();
const ui = @import("nanoui").ui;
const Picture = @import("../Picture.zig");
const ImageCache = @import("../ui/ImageCache.zig");
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Session = matrix.auth.Session;
const Failure = Action.Failure;
const Outcome = Action.Outcome;
const events = matrix.media_events;
const Wake = @import("../calls/MediaEngine.zig").Wake;

pub const max_transfers = 3;
/// Largest file that `fetch_media` returns in memory. `save_media` streams larger ones.
pub const max_fetch_bytes: u64 = 50 * 1024 * 1024;
const max_still_bytes = 512 * 1024;
/// For decoding such a picture. A small file can claim a huge one.
const max_still_memory = 32 * 1024 * 1024;
pub const max_save_bytes: u64 = 4 * 1024 * 1024 * 1024;
pub const cache_config: matrix.MediaCache.Config = .{
    .max_bytes = 256 * 1024 * 1024,
    .max_entry_bytes = max_fetch_bytes,
};
pub const private_file: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;

/// The media of an `m.room.message` content, or null if it is not valid media.
pub fn parse(a: std.mem.Allocator, content: std.json.Value) error{OutOfMemory}!?events.MediaContent {
    return events.parseFromValue(a, content) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidMediaEvent => null,
    };
}

const Slot = struct {
    action: Action,
    /// A refreshed token was already tried.
    retried: bool,
    /// Private copy, because the worker may refresh its session during a transfer. Null for a local one.
    session: ?Session,
    future: std.Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),
    transferred: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),

    fn callback(self: *Slot) matrix.HttpClient.ProgressCallback {
        return .{ .context = self, .on_progress = onProgress };
    }

    fn onProgress(context: ?*anyopaque, progress_now: matrix.HttpClient.Progress) void {
        const self: *Slot = @ptrCast(@alignCast(context.?));
        self.total.store(progress_now.total_bytes orelse 0, .monotonic);
        self.transferred.store(progress_now.bytes_transferred, .monotonic);
    }
};
const Queued = struct { action: Action, retried: bool = false };

queue: std.ArrayList(Queued) = .empty,
slots: [max_transfers]?Slot = @splat(null),
/// Upload limit of the server in bytes. 0 until an upload asked for it.
upload_limit: std.atomic.Value(u64) = .init(0),
cache: ?matrix.MediaCache = null,
cache_opened: bool = false,
cache_mutex: std.Io.Mutex = .init,

/// Takes ownership of `action` unless it fails.
pub fn submit(self: *Media, action: Action) error{OutOfMemory}!void {
    try self.queue.append(gpa, .{ .action = action });
}

pub fn isBusy(self: *const Media) bool {
    for (&self.slots) |*slot| if (slot.* != null) return true;
    return self.queue.items.len != 0;
}

/// Whether a transfer runs. Nothing tells how far it got, only that it ended.
pub fn isTransferring(self: *const Media) bool {
    return for (&self.slots) |*slot| {
        if (slot.* != null) break true;
    } else false;
}

/// Whether the next `poll` ends or starts a transfer that waits. `can_start` as with a session in `PollContext`.
pub fn needsPoll(self: *const Media, can_start: bool) bool {
    const has_room = for (&self.slots) |*slot| {
        if (slot.* == null) break true;
    } else false;
    return for (self.queue.items) |*item| {
        if (item.action.outcome != null or has_room and (can_start or isLocal(&item.action)) and !self.isFetching(&item.action)) break true;
    } else false;
}

pub fn progress(self: *const Media, id: u64) ?matrix.HttpClient.Progress {
    for (&self.slots) |*optional| if (optional.*) |*slot| if (slot.action.id == id) {
        const total = slot.total.load(.monotonic);
        return .{ .bytes_transferred = slot.transferred.load(.monotonic), .total_bytes = if (total == 0) null else total };
    };
    return null;
}

/// Stops a transfer. It completes as canceled, unless it had already finished.
pub fn cancel(self: *Media, io: std.Io, id: u64) bool {
    for (self.queue.items) |*item| if (item.action.id == id) {
        item.action.fail(.canceled);
        return true;
    };
    for (&self.slots) |*optional| if (optional.*) |*slot| if (slot.action.id == id) {
        slot.future.cancel(io);
        return true;
    };
    return false;
}

/// Makes every waiting transfer fail at the next `poll`.
pub fn failQueued(self: *Media, kind: Failure.Kind) void {
    for (self.queue.items) |*item| item.action.fail(kind);
}

pub fn deinit(self: *Media, io: std.Io) void {
    for (&self.slots) |*optional| if (optional.*) |*slot| {
        slot.future.cancel(io);
        if (slot.session) |*session| session.deinit(gpa);
        slot.action.deinit();
    };
    for (self.queue.items) |*item| item.action.deinit();
    self.queue.deinit(gpa);
    if (self.cache) |*cache| cache.deinit();
    self.* = .{};
}

pub const PollContext = struct {
    key: Inbox.CacheKey,
    /// Null while only local transfers may start, because the worker may be changing the session.
    session: ?*const Session,
    http: ?*matrix.HttpClient,
    offline: bool,
    rooms: []const Inbox.Room,
    crypto: Crypto.Status,
    wake: Wake = .{},
};

pub const Finished = struct {
    /// Transfers with an outcome, and uploads whose event the worker must send.
    actions: std.ArrayList(Action) = .empty,
    /// The server refused the token. Refresh it, and the transfer repeats.
    needs_refresh: bool = false,
};

/// Collects finished transfers and starts queued ones. Call it from the UI thread.
pub fn poll(self: *Media, io: std.Io, ctx: PollContext) Finished {
    var finished: Finished = .{};
    for (&self.slots) |*optional| {
        const slot = &(optional.* orelse continue);
        if (!slot.done.load(.acquire)) continue;
        slot.future.await(io);
        const can_refresh = if (slot.session) |session| session.refresh_token != null else false;
        if (slot.session) |*session| session.deinit(gpa);
        var action = slot.action;
        const retried = slot.retried;
        optional.* = null;
        if (action.outcome) |outcome| if (outcome == .failed and outcome.failed.refreshable and can_refresh and !retried) {
            action.outcome = null;
            finished.needs_refresh = true;
            self.queue.insert(gpa, 0, .{ .action = action, .retried = true }) catch action.deinit();
            continue;
        };
        finished.actions.append(gpa, action) catch action.deinit();
    }

    var index: usize = 0;
    while (index < self.queue.items.len) {
        if (self.queue.items[index].action.outcome == null) {
            index += 1;
            continue;
        }
        var canceled = self.queue.orderedRemove(index).action;
        finished.actions.append(gpa, canceled) catch canceled.deinit();
    }
    if (finished.needs_refresh) return finished;

    const can_start = ctx.session != null and ctx.http != null;
    for (&self.slots) |*optional| {
        if (optional.* != null) continue;
        const next = for (self.queue.items, 0..) |*queued, at| {
            if ((can_start or isLocal(&queued.action)) and !self.isFetching(&queued.action)) break at;
        } else break;
        const item = self.queue.orderedRemove(next);
        var action = item.action;
        self.start(io, ctx, optional, item) catch {
            optional.* = null;
            action.fail(.internal);
            finished.actions.append(gpa, action) catch action.deinit();
        };
    }
    return finished;
}

fn isLocal(action: *const Action) bool {
    return switch (action.request) {
        inline .fetch_media, .fetch_thumbnail => |r| r.local,
        else => false,
    };
}

/// Whether the file is on its way for another transfer. It is in the cache after that, as for a video
/// that starts to play while its cover is made.
fn isFetching(self: *const Media, action: *const Action) bool {
    const wanted = fetched(action) orelse return false;
    for (&self.slots) |*optional| if (optional.*) |*slot| {
        if (std.mem.eql(u8, fetched(&slot.action) orelse continue, wanted)) return true;
    };
    return false;
}

fn fetched(action: *const Action) ?Text {
    if (action.request != .fetch_media) return null;
    return switch (action.request.fetch_media.source) {
        .plain => |uri| uri.bytes,
        .encrypted => |file| file.url,
    };
}

fn start(self: *Media, io: std.Io, ctx: PollContext, optional: *?Slot, item: Queued) !void {
    const is_local = isLocal(&item.action);
    var copy: ?Session = if (is_local) null else try copySession(ctx.session.?);
    errdefer if (copy) |*session| session.deinit(gpa);
    optional.* = .{ .action = item.action, .retried = item.retried, .session = copy };
    const slot = &optional.*.?;
    var room_encrypted: ?bool = null;
    if (item.action.request == .send_media) for (ctx.rooms) |room| {
        if (std.mem.eql(u8, room.id, item.action.request.send_media.room_id)) room_encrypted = room.encrypted;
    };
    slot.future = try io.concurrent(run, .{ self, slot, Job{
        .io = io,
        .http = if (is_local) null else ctx.http.?,
        .key = ctx.key,
        .offline = ctx.offline or is_local,
        .room_encrypted = room_encrypted,
        .crypto = ctx.crypto,
        .wake = ctx.wake,
    } });
}

fn copySession(session: *const Session) !Session {
    return Session.init(gpa, .{
        .base_url = session.base_url,
        .scheme_policy = session.scheme_policy,
        .user_id = session.user_id,
        .access_token = session.access_token,
        .device_id = session.device_id,
        .refresh_token = session.refresh_token,
    });
}

const Job = struct {
    io: std.Io,
    /// Null for a local transfer, which counts as offline.
    http: ?*matrix.HttpClient,
    key: Inbox.CacheKey,
    offline: bool,
    /// Last known state of the target room. Null if it is not joined.
    room_encrypted: ?bool,
    crypto: Crypto.Status,
    wake: Wake,
};

fn run(self: *Media, slot: *Slot, job: Job) void {
    defer {
        slot.done.store(true, .release);
        job.wake.call();
    }
    slot.action.outcome = self.execute(slot, job) catch |err| .{ .failed = .fromError(err) };
}

fn execute(self: *Media, slot: *Slot, job: Job) anyerror!?Outcome {
    const a = slot.action.arena.allocator();
    return switch (slot.action.request) {
        .fetch_media => |r| blk: {
            if (r.smaller) |wanted| if (try self.smaller(a, slot, job, r.source, wanted, r.max_bytes)) |outcome| break :blk outcome;
            var outcome = try self.fetch(a, slot, job, r.source, r.content_type, r.max_bytes);
            // Only for showing. `save_media` writes the file as it is.
            if (outcome == .media and !r.for_player) if (try Picture.toPng(a, job.io, outcome.media.bytes)) |done| {
                outcome.media = .{ .bytes = done.png, .content_type = "image/png" };
            };
            break :blk outcome;
        },
        .fetch_thumbnail => |r| blk: {
            const side = r.still orelse break :blk try self.thumbnail(a, slot, job, r);
            // The view frees the action, so only the small result goes there.
            var scratch: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa);
            defer scratch.deinit();
            const outcome = try self.thumbnail(scratch.allocator(), slot, job, r);
            if (outcome != .media) break :blk outcome;
            // A server may answer with the whole picture.
            if (outcome.media.bytes.len > max_still_bytes) break :blk refuse(.no_thumbnail);
            const bytes = if (try Picture.toPng(scratch.allocator(), job.io, outcome.media.bytes)) |done| done.png else outcome.media.bytes;
            var bounded: Bounded = .{ .left = max_still_memory };
            const memory = bounded.allocator();
            const picture = ui.decodeImage(memory, bytes, side) catch break :blk refuse(.no_thumbnail);
            defer memory.free(picture.bgra);
            break :blk .{ .still = .{ .bgra = try a.dupe(u8, picture.bgra), .width = picture.w, .height = picture.h } };
        },
        .link_preview => |r| if (job.offline) refuse(.offline) else try @import("LinkPreview.zig").fetch(job.io, a, job.http.?, &slot.session.?, r.url),
        .save_media => |r| try self.save(a, slot, job, r.source, r.path, r.overwrite),
        .send_media => |*r| try self.upload(a, slot, job, r),
        .set_avatar => |r| try setAvatar(a, slot, job, r.path),
        .change_pack => |r| try addToPack(a, slot, job, r),
        .set_room_avatar => |r| try setRoomAvatar(a, slot, job, r.room_id, r.path),
        else => unreachable,
    };
}

/// Gives no more than `left` bytes at a time, and wipes what comes back.
const Bounded = struct {
    left: usize,

    const child = session_mod.zeroing_gpa;

    fn allocator(self: *Bounded) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (len > self.left) return null;
        const bytes = child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.left -= len;
        return bytes;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        child.rawFree(memory, alignment, ret_addr);
        self.left += memory.len;
    }
};

fn refuse(kind: Failure.Kind) Outcome {
    return .{ .failed = .{ .kind = kind, .retryable = kind == .offline } };
}

fn getCache(self: *Media, io: std.Io, key: Inbox.CacheKey) !?*matrix.MediaCache {
    try self.cache_mutex.lock(io);
    defer self.cache_mutex.unlock(io);
    if (!self.cache_opened) {
        const path = try key.path(".media");
        defer gpa.free(path);
        self.cache = matrix.MediaCache.open(gpa, io, path, cache_config) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => null,
        };
        self.cache_opened = true;
    }
    return if (self.cache) |*cache| cache else null;
}

/// A broken cache or entry counts as a miss.
fn lookUp(self: *Media, a: std.mem.Allocator, job: Job, key: matrix.MediaCache.Key) !?matrix.MediaCache.CachedBlob {
    const cache = try self.getCache(job.io, job.key) orelse return null;
    return cache.getAlloc(a, job.io, key, max_fetch_bytes) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn remember(self: *Media, job: Job, key: matrix.MediaCache.Key, content_type: ?Text, bytes: Text, sha256: ?[32]u8) !void {
    const cache = try self.getCache(job.io, job.key) orelse return;
    _ = cache.put(job.io, key, content_type, bytes, sha256) catch |err| if (err == error.Canceled) return error.Canceled;
}

/// Downloads into `bytes`. Returns the content type, or the failure.
const Received = union(enum) { content_type: ?Text, failed: Failure };

fn receive(job: Job, result: anyerror!matrix.media.DownloadOutcome) !Received {
    return switch (try result) {
        .downloaded => |meta| .{ .content_type = meta.content_type },
        // The buffer grew beyond the available memory.
        .failed => |reason| if (reason == .write_failed) error.OutOfMemory else .{ .failed = .from(reason, job.io) },
    };
}

fn fetch(self: *Media, a: std.mem.Allocator, slot: *Slot, job: Job, source: events.Source, hint: ?Text, max_bytes: u64) !Outcome {
    switch (source) {
        .plain => |uri| {
            const options: matrix.media.DownloadOptions = .{ .max_body_bytes = max_bytes, .progress = slot.callback() };
            return self.fetchPlain(a, slot, job, .{ .original = uri }, hint, options);
        },
        .encrypted => |file| {
            const uri = file.mxcUri() catch return refuse(.invalid_request);
            const key: matrix.MediaCache.Key = .{ .encrypted_blob = .{ .uri = uri, .sha256 = file.sha256 } };
            var material = file.toMaterial();
            defer material.deinit();
            if (try self.lookUp(gpa, job, key)) |hit| {
                var blob = hit;
                defer blob.deinit(gpa);
                if (matrix.encrypted_media.decryptAlloc(a, material, blob.bytes)) |bytes| {
                    return .{ .media = .{ .bytes = bytes, .content_type = hint } };
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            }
            if (job.offline) return refuse(.offline);
            var ciphertext: std.Io.Writer.Allocating = .init(gpa);
            defer ciphertext.deinit();
            switch (try receive(job, matrix.media.download(job.http.?, a, &slot.session.?, file.url, &ciphertext.writer, .{ .max_body_bytes = max_bytes, .progress = slot.callback() }))) {
                .content_type => {},
                .failed => |failure| return .{ .failed = failure },
            }
            const bytes = matrix.encrypted_media.decryptAlloc(a, material, ciphertext.written()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.HashMismatch => return refuse(.hash_mismatch),
            };
            try self.remember(job, key, null, ciphertext.written(), file.sha256);
            return .{ .media = .{ .bytes = bytes, .content_type = hint } };
        },
    }
}

fn fetchPlain(self: *Media, a: std.mem.Allocator, slot: *Slot, job: Job, key: matrix.MediaCache.Key, hint: ?Text, options: anytype) !Outcome {
    if (try self.lookUp(a, job, key)) |blob| return .{ .media = .{ .bytes = blob.bytes, .content_type = blob.content_type orelse hint } };
    if (job.offline) return refuse(.offline);
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const result = if (@TypeOf(options) == matrix.media.ThumbnailOptions)
        matrix.media.thumbnail(job.http.?, a, &slot.session.?, key.thumbnail.uri.bytes, &body.writer, options)
    else
        matrix.media.download(job.http.?, a, &slot.session.?, key.original.bytes, &body.writer, options);
    const content_type = switch (try receive(job, result)) {
        .content_type => |content_type| content_type,
        .failed => |failure| return .{ .failed = failure },
    };
    try self.remember(job, key, content_type, body.written(), null);
    return .{ .media = .{ .bytes = try a.dupe(u8, body.written()), .content_type = content_type orelse hint } };
}

fn thumbnail(self: *Media, a: std.mem.Allocator, slot: *Slot, job: Job, request: Action.Thumbnail) !Outcome {
    const content = request.content;
    const own: ?events.ThumbnailSource = if (content.info) |info| info.thumbnail_source else null;
    const uri = blk: {
        if (own) |source| switch (source) {
            .encrypted => |file| return self.fetch(a, slot, job, .{ .encrypted = file }, if (content.info.?.thumbnail_info) |info| info.mimetype else null, max_fetch_bytes),
            .plain => |uri| break :blk uri,
        };
        // A server cannot scale encrypted media.
        if (content.source == .encrypted or content.msgtype != .image) return refuse(.no_thumbnail);
        break :blk content.source.plain;
    };
    const key: matrix.MediaCache.Key = .{ .thumbnail = .{
        .uri = uri,
        .width = request.width,
        .height = request.height,
        .method = switch (request.method) {
            .crop => .crop,
            .scale => .scale,
        },
        .animated = false,
    } };
    const options: matrix.media.ThumbnailOptions = .{
        .width = request.width,
        .height = request.height,
        .method = request.method,
        .animated = false,
        .max_body_bytes = max_fetch_bytes,
        .progress = slot.callback(),
    };
    return self.fetchPlain(a, slot, job, key, null, options);
}

/// Null if the whole picture is needed, as the server has no smaller one or it cannot be shown.
fn smaller(self: *Media, a: std.mem.Allocator, slot: *Slot, job: Job, source: events.Source, wanted: Action.Smaller, max_bytes: u64) !?Outcome {
    var outcome = if (wanted.file) |file|
        try self.fetch(a, slot, job, .{ .encrypted = file }, null, max_bytes)
    else
        // Not the thumbnail that the event names, which could be of anything.
        try self.thumbnail(a, slot, job, .{ .content = .{ .msgtype = .image, .body = "", .source = source }, .width = wanted.width, .height = wanted.height });
    if (outcome == .failed) return if (outcome.failed.kind == .canceled or outcome.failed.refreshable) outcome else null;
    if (try Picture.toPng(a, job.io, outcome.media.bytes)) |done| outcome.media = .{ .bytes = done.png, .content_type = "image/png" };
    if (outcome.media.bytes.len > ImageCache.max_entry_bytes) return null;
    if (!ImageCache.hasEnd(outcome.media.bytes)) return null;
    // Only a look at the pixels tells whether it is damaged otherwise.
    const memory = std.heap.page_allocator;
    const picture = ui.decodeImage(memory, outcome.media.bytes, @max(wanted.width, wanted.height)) catch return null;
    defer picture.deinit(memory);
    // Some are made for a list and would be a blur here.
    return if (picture.w * 2 < wanted.width and picture.h * 2 < wanted.height) null else outcome;
}

const Uploaded = union(enum) { picture: struct { uri: matrix.MxcUri, content_type: Text, bytes: Text, size: ?ui.Size }, failed: Outcome };

/// Uploads a picture for everyone to see, never encrypted and without the name of the file.
/// With `measure`, only one that can be drawn, whose size is then known.
fn uploadPicture(a: std.mem.Allocator, slot: *Slot, job: Job, path: Text, measure: bool) !Uploaded {
    const io = job.io;
    if (job.offline) return .{ .failed = refuse(.offline) };
    var bytes: Text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(ImageCache.max_entry_bytes)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .failed = refuse(.too_large) },
        else => .{ .failed = try fileFailure(err) },
    };
    // Other clients read fewer formats.
    if (try Picture.toPng(a, io, bytes)) |converted| bytes = converted.png;
    const content_type = ImageCache.contentType(bytes) orelse return .{ .failed = refuse(.file) };
    const size: ?ui.Size = if (measure) size: {
        const memory = std.heap.page_allocator;
        // Longer sides are not told as they are, but their ratio stays.
        const picture = ui.decodeImage(memory, bytes, 4096) catch return .{ .failed = refuse(.file) };
        defer picture.deinit(memory);
        break :size .{ .w = @floatFromInt(picture.w), .h = @floatFromInt(picture.h) };
    } else null;
    var reader: std.Io.Reader = .fixed(bytes);
    return switch (try matrix.media.upload(job.http.?, a, &slot.session.?, &reader, bytes.len, .{ .content_type = content_type, .progress = slot.callback() })) {
        .uploaded => |uri| if (matrix.MxcUri.parse(uri)) |parsed| .{ .picture = .{ .uri = parsed, .content_type = content_type, .bytes = bytes, .size = size } } else |_| .{ .failed = refuse(.invalid_response) },
        .failed => |reason| .{ .failed = .{ .failed = .from(reason, io) } },
    };
}

fn setAvatar(a: std.mem.Allocator, slot: *Slot, job: Job, path: Text) !Outcome {
    const uri = switch (try uploadPicture(a, slot, job, path, false)) {
        .picture => |picture| picture.uri,
        .failed => |outcome| return outcome,
    };
    return switch (try matrix.profile.set(job.http.?, a, &slot.session.?, .{ .avatar_url = uri }, .{})) {
        .done => .done,
        .failed => |reason| .{ .failed = .from(reason, job.io) },
    };
}

fn addToPack(a: std.mem.Allocator, slot: *Slot, job: Job, change: Inbox.PackChange) !Outcome {
    const picture = switch (try uploadPicture(a, slot, job, change.edit.add.path, true)) {
        .picture => |picture| picture,
        .failed => |outcome| return outcome,
    };
    return Inbox.PackChange.run(job.io, a, job.http.?, &slot.session.?, change, .{
        .url = picture.uri.bytes,
        .mimetype = picture.content_type,
        .size = picture.bytes.len,
        .w = @intFromFloat(picture.size.?.w),
        .h = @intFromFloat(picture.size.?.h),
    });
}

fn setRoomAvatar(a: std.mem.Allocator, slot: *Slot, job: Job, room_id: Text, path: Text) !Outcome {
    if (job.offline) return refuse(.offline);
    const uri = switch (try uploadPicture(a, slot, job, path, false)) {
        .picture => |picture| picture.uri,
        .failed => |outcome| return outcome,
    };
    const content = try std.json.Stringify.valueAlloc(a, .{ .url = uri.bytes }, .{});
    return switch (try matrix.rooms.putState(job.http.?, a, &slot.session.?, .{ .room_id = room_id, .event_type = "m.room.avatar", .content = content }, .{})) {
        .sent => .done,
        .failed => |reason| .{ .failed = .from(reason, job.io) },
    };
}

/// Writes the media to `path`, which appears only once the file is complete and verified.
fn save(self: *Media, a: std.mem.Allocator, slot: *Slot, job: Job, source: events.Source, path: Text, overwrite: bool) !Outcome {
    const io = job.io;
    var file = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = overwrite }) catch |err| return fileFailure(err);
    defer file.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    var writer = file.file.writer(io, &buffer);

    const key: matrix.MediaCache.Key = switch (source) {
        .plain => |uri| .{ .original = uri },
        .encrypted => |encrypted| .{ .encrypted_blob = .{ .uri = encrypted.mxcUri() catch return refuse(.invalid_request), .sha256 = encrypted.sha256 } },
    };
    const is_cached = if (try self.getCache(io, job.key)) |cache| try cache.contains(io, key) else false;
    if (is_cached or job.offline) {
        const outcome = try self.fetch(a, slot, job, source, null, max_fetch_bytes);
        if (outcome == .failed) return outcome;
        writer.interface.writeAll(outcome.media.bytes) catch return writeFailure(&writer);
    } else {
        const result = switch (source) {
            .plain => |uri| try matrix.media.download(job.http.?, a, &slot.session.?, uri.bytes, &writer.interface, .{ .max_body_bytes = max_save_bytes, .progress = slot.callback() }),
            .encrypted => |encrypted| try matrix.media.downloadEncrypted(job.http.?, a, &slot.session.?, encrypted, &writer.interface, .{ .max_body_bytes = max_save_bytes, .progress = slot.callback() }),
        };
        if (result == .failed) return .{ .failed = .from(result.failed, io) };
    }
    writer.interface.flush() catch return writeFailure(&writer);
    (if (overwrite) file.replace(io) else file.link(io)) catch |err| return fileFailure(err);
    return .done;
}

fn writeFailure(writer: *std.Io.File.Writer) error{Canceled}!Outcome {
    return fileFailure(writer.err orelse error.WriteFailed);
}

pub fn fileFailure(err: anyerror) error{Canceled}!Outcome {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.PathAlreadyExists => refuse(.file_exists),
        else => refuse(.file),
    };
}

/// Creates a file that only the user can read. Fails if it exists.
pub fn writeFile(io: std.Io, path: Text, bytes: Text) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = private_file });
    defer file.deinit(io);
    var writer = file.file.writer(io, &.{});
    writer.interface.writeAll(bytes) catch return writer.err orelse error.WriteFailed;
    try file.link(io);
}

/// Uploads the file, encrypted if the room is. Returns null once `uploaded` is set.
fn upload(self: *Media, a: std.mem.Allocator, slot: *Slot, job: Job, request: *Action.SendMedia) !?Outcome {
    const io = job.io;
    const known = job.room_encrypted orelse return refuse(.forbidden);
    if (job.offline) return refuse(.offline);
    // Asked before the upload, because an upload already reveals the content to the server.
    const encrypted = known or switch (try checkEncryption(a, job, slot.session.?, request.room_id)) {
        .encrypted => |value| value,
        .failed => |failure| return .{ .failed = failure },
    };
    if (encrypted) switch (job.crypto) {
        .ready => {},
        .disabled => return refuse(.crypto_disabled),
        else => return refuse(.crypto_unavailable),
    };

    if (request.sticker) |url| {
        const uri = matrix.MxcUri.parse(url) catch return refuse(.invalid_request);
        if (!encrypted) {
            request.transaction_id = matrix.send.newTransactionId(io);
            request.uploaded = describe(request.*, .{ .plain = uri }, request.size, null);
            return null;
        }
        // The address in the pack would tell the server which sticker it is.
        switch (try self.fetch(a, slot, job, .{ .plain = uri }, null, ImageCache.max_entry_bytes)) {
            .media => |media| {
                request.bytes = media.bytes;
                if (request.content_type.len == 0) request.content_type = media.content_type orelse "";
            },
            else => |outcome| return outcome,
        }
    }

    const file = if (request.bytes == null) std.Io.Dir.cwd().openFile(io, request.path, .{}) catch |err| return try fileFailure(err) else null;
    defer if (file) |f| f.close(io);
    const size = if (file) |f| size: {
        const info = f.stat(io) catch |err| return try fileFailure(err);
        if (info.kind != .file) return refuse(.file);
        break :size info.size;
    } else request.bytes.?.len;
    const limit = switch (try matrix.media.getConfig(job.http.?, a, &slot.session.?, .{})) {
        .config => |config| config.max_upload_size,
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    self.upload_limit.store(limit orelse 0, .monotonic);

    var buffer: [64 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    var file_reader = if (file) |f| f.reader(io, &buffer) else undefined;
    var memory: std.Io.Reader = .fixed(request.bytes orelse "");
    const reader = if (file != null) &file_reader.interface else &memory;
    // The name of an encrypted file is sent only inside the encrypted event.
    const source: events.Source = if (encrypted) switch (try matrix.media.uploadEncrypted(job.http.?, a, &slot.session.?, reader, size, .{
        .max_upload_size = limit,
        .progress = slot.callback(),
    })) {
        .uploaded => |uploaded| .{ .encrypted = uploaded },
        .failed => |reason| return .{ .failed = .from(reason, io) },
    } else switch (try matrix.media.upload(job.http.?, a, &slot.session.?, reader, size, .{
        .content_type = request.content_type,
        .filename = std.fs.path.basename(request.path),
        .max_upload_size = limit,
        .progress = slot.callback(),
    })) {
        .uploaded => |uri| .{ .plain = matrix.MxcUri.parse(uri) catch return refuse(.invalid_response) },
        .failed => |reason| return .{ .failed = .from(reason, io) },
    };
    request.transaction_id = matrix.send.newTransactionId(io);
    request.uploaded = describe(request.*, source, size, if (request.cover) |png| try uploadCover(a, slot, job, png, encrypted, limit) else null);
    return null;
}

/// Null if that fails, as the video is worth sending without it.
fn uploadCover(a: std.mem.Allocator, slot: *Slot, job: Job, png: Text, encrypted: bool, limit: ?u64) !?events.ThumbnailSource {
    var reader: std.Io.Reader = .fixed(png);
    if (encrypted) return switch (try matrix.media.uploadEncrypted(job.http.?, a, &slot.session.?, &reader, png.len, .{ .max_upload_size = limit })) {
        .uploaded => |file| .{ .encrypted = file },
        .failed => null,
    };
    return switch (try matrix.media.upload(job.http.?, a, &slot.session.?, &reader, png.len, .{ .content_type = "image/png", .max_upload_size = limit })) {
        .uploaded => |uri| .{ .plain = matrix.MxcUri.parse(uri) catch return null },
        .failed => null,
    };
}

fn describe(request: Action.SendMedia, source: events.Source, size: ?u64, cover: ?events.ThumbnailSource) events.MediaContent {
    const visual = request.msgtype == .image or request.msgtype == .video;
    const timed = request.msgtype == .audio or request.msgtype == .video;
    const name = std.fs.path.basename(request.path);
    return .{
        .msgtype = request.msgtype,
        .body = request.caption orelse name,
        .filename = if (request.caption != null and request.sticker == null) name else null,
        .source = source,
        .info = .{
            .mimetype = if (request.content_type.len > 0) request.content_type else null,
            .size = size,
            .w = if (visual) request.width else null,
            .h = if (visual) request.height else null,
            .duration = if (timed) request.duration_ms else null,
            .thumbnail_source = cover,
            .thumbnail_info = if (cover != null) .{
                .mimetype = "image/png",
                .size = request.cover.?.len,
                // Where every PNG has them.
                .w = std.mem.readInt(u32, request.cover.?[16..20], .big),
                .h = std.mem.readInt(u32, request.cover.?[20..24], .big),
            } else null,
        },
    };
}

const Encryption = union(enum) { encrypted: bool, failed: Failure };

/// Asks the server whether the room is encrypted. Any unclear answer is a failure.
fn checkEncryption(a: std.mem.Allocator, job: Job, session: Session, room_id: Text) !Encryption {
    const room: std.Uri.Component = .{ .raw = room_id };
    const url = try std.fmt.allocPrint(a, "{s}/_matrix/client/v3/rooms/{f}/state/m.room.encryption/", .{
        session.base_url,
        std.fmt.alt(room, .formatEscaped),
    });
    const authorization = try std.fmt.allocPrint(a, "Bearer {s}", .{session.access_token});
    defer std.crypto.secureZero(u8, authorization);
    const response = job.http.?.get(a, url, .{
        .max_body_bytes = 64 * 1024,
        .headers = &.{.{ .name = "authorization", .value = authorization }},
        .credential_policy = switch (session.scheme_policy) {
            .allow_loopback_http => .allow_loopback_http,
            else => .https_only,
        },
    }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory, error.ConcurrencyUnavailable => |other| return other,
        else => return .{ .failed = .{ .kind = .network, .retryable = true } },
    };
    if (response.status == 200) return .{ .encrypted = true };
    if (response.status == 404) {
        const doc = matrix.parseJson(a, response.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failed = .{ .kind = .encryption_unknown } },
        };
        if (std.mem.eql(u8, Inbox.string(doc.value, "errcode") orelse "", "M_NOT_FOUND")) return .{ .encrypted = false };
        return .{ .failed = .{ .kind = .encryption_unknown } };
    }
    var failure: Failure = .fromStatus(response.status, response.retry_after, job.io);
    if (!failure.session_ended) failure.kind = .encryption_unknown;
    return .{ .failed = failure };
}
