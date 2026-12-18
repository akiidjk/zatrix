const std = @import("std");
const matrix = @import("matrix");
const Store = @import("matrix_sqlite").Store;
const gpa = std.heap.c_allocator;
const Text = []const u8;
const Session = matrix.auth.Session;

pub const Room = struct { id: Text, title: Text };
pub const Message = struct { sender: Text, body: Text, time: Text };

fn Snapshot(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator = .init(gpa),
        items: []const T = &.{},
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = .{};
        }
    };
}
const Rooms = Snapshot(Room);
const Messages = Snapshot(Message);

fn field(value: std.json.Value, key: Text) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: std.json.Value, key: Text) ?Text {
    const v = field(value, key) orelse return null;
    return if (v == .string and v.string.len != 0) v.string else null;
}

fn title(a: std.mem.Allocator, room: *const matrix.SyncStore.Room, id: Text) !Text {
    for ([_]Text{ "m.room.name", "m.room.canonical_alias" }, [_]Text{ "name", "alias" }) |kind, key| {
        const raw = room.stateEvent(kind, "") orelse continue;
        var doc = matrix.parseJson(gpa, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer doc.deinit();
        const content = field(doc.value, "content") orelse continue;
        if (string(content, key)) |name| return a.dupe(u8, name);
    }
    return if (room.heroes.len > 0) a.dupe(u8, room.heroes[0]) else id;
}

fn message(a: std.mem.Allocator, raw: Text) !?Message {
    var doc = matrix.parseJson(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer doc.deinit();
    const event = doc.value;
    const kind = string(event, "type") orelse return null;
    const body = if (std.mem.eql(u8, kind, "m.room.encrypted")) "Encrypted message" else if (std.mem.eql(u8, kind, "m.room.message")) string(field(event, "content") orelse return null, "body") orelse return null else return null;
    const stamp = field(event, "origin_server_ts") orelse return null;
    // The SDK preserves JSON numbers as their original tokens.
    if (stamp != .number_string) return null;
    const millis = std.fmt.parseInt(u64, stamp.number_string, 10) catch return null;
    const minutes = millis / 60000;
    return .{ .sender = try a.dupe(u8, string(event, "sender") orelse return null), .body = try a.dupe(u8, body), .time = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ minutes / 60 % 24, minutes % 60 }) };
}

const Cache = struct {
    root: Text,
    session: *const Session,
    fn open(self: Cache, io: std.Io) !Store {
        const s = self.session;
        const device = s.device_id orelse return error.NoDevice;
        if (!std.fs.path.isAbsolute(self.root)) return error.NoDataDir;
        const dir = try std.fs.path.join(gpa, &.{ self.root, "zatrix" });
        defer gpa.free(dir);
        const permissions: std.Io.Dir.Permissions = if (@hasDecl(std.Io.Dir.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
        const directory = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = permissions, .open_options = .{ .follow_symlinks = false, .iterate = true } });
        defer directory.close(io);
        if (@hasDecl(std.Io.Dir.Permissions, "fromMode")) try directory.setPermissions(io, permissions);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_]Text{ s.base_url, s.user_id, device }) |part| {
            hash.update(part);
            hash.update(&.{0});
        }
        const file = std.fmt.bytesToHex(hash.finalResult(), .lower) ++ ".sqlite";
        const path = try std.fs.path.join(gpa, &.{ dir, file });
        defer gpa.free(path);
        return Store.open(io, gpa, path, .{ .user_id = s.user_id, .device_id = device });
    }
};

pub const Worker = struct {
    http: ?matrix.HttpClient = null,
    client: ?matrix.SyncClient = null,
    done: std.atomic.Value(bool) = .init(false),
    job: ?std.Io.Future(?Rooms) = null,
    failed: bool = false,
    rooms: Rooms = .{},
    ready: bool = false,
    loaded: bool = false,

    fn step(self: *Worker, io: std.Io, cache: Cache) !Rooms {
        var db = try cache.open(io);
        defer db.close();
        if (self.http == null) self.http = matrix.HttpClient.init(gpa, io);
        if (self.client == null) {
            const saved = try db.load(gpa);
            self.client = matrix.SyncClient.init(gpa, &self.http.?, cache.session);
            self.client.?.store = saved;
        } else {
            var out = try self.client.?.next(.{});
            defer out.deinit(gpa);
            if (out != .updated) return error.SyncFailed;
            try db.save(out.updated.changes);
        }
        var result: Rooms = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();
        var list: std.ArrayList(Room) = .empty;
        var iter = self.client.?.store.rooms.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.membership != .join) continue;
            const id = try a.dupe(u8, entry.key_ptr.*);
            try list.append(a, .{ .id = id, .title = try title(a, entry.value_ptr, id) });
        }
        std.mem.sort(Room, list.items, {}, struct {
            fn less(_: void, x: Room, y: Room) bool {
                return std.ascii.lessThanIgnoreCase(x.title, y.title);
            }
        }.less);
        result.items = list.items;
        return result;
    }

    fn run(self: *Worker, io: std.Io, cache: Cache) ?Rooms {
        defer self.done.store(true, .release);
        return self.step(io, cache) catch {
            if (self.client) |*client| client.deinit();
            self.client = null;
            return null;
        };
    }

    pub fn poll(self: *Worker, io: std.Io, root: Text, s: *const Session) bool {
        var changed = false;
        if (self.job) |*job| {
            if (!self.done.load(.acquire)) return false;
            const result = job.await(io);
            self.job = null;
            if (result) |rooms| {
                self.rooms.deinit();
                self.rooms = rooms;
                self.ready = self.ready or self.loaded;
                self.loaded = true;
                changed = true;
            } else {
                self.failed = true;
                self.loaded = false;
                self.ready = false;
            }
        }
        if (!self.failed) {
            self.done.store(false, .monotonic);
            self.job = io.concurrent(run, .{ self, io, Cache{ .root = root, .session = s } }) catch {
                self.failed = true;
                return changed;
            };
        }
        return changed;
    }

    pub fn deinit(self: *Worker, io: std.Io) void {
        if (self.job) |*job| if (job.cancel(io)) |result| {
            var rooms = result;
            rooms.deinit();
        };
        if (self.client) |*client| client.deinit();
        if (self.http) |*http| http.deinit();
        self.rooms.deinit();
        self.* = .{};
    }
};

pub const Reader = struct {
    job: ?std.Io.Future(?Messages) = null,
    done: std.atomic.Value(bool) = .init(false),
    messages: Messages = .{},
    failed: bool = false,
    dirty: bool = false,

    fn read(io: std.Io, cache: Cache, id: Text) !Messages {
        var db = try cache.open(io);
        defer db.close();
        var result: Messages = .{};
        errdefer result.deinit();
        const a = result.arena.allocator();
        var list: std.ArrayList(Message) = .empty;
        var before: ?i64 = null;
        for (0..10) |_| {
            var rows = try db.timeline(gpa, id, before, 10);
            defer rows.deinit();
            for (rows.items) |row| {
                before = row.position;
                if (try message(a, row.event.bytes)) |m| try list.append(a, m);
            }
            if (rows.items.len < 10) break;
        }
        std.mem.reverse(Message, list.items);
        result.items = list.items;
        return result;
    }

    fn run(self: *Reader, io: std.Io, cache: Cache, id: Text) ?Messages {
        defer self.done.store(true, .release);
        return read(io, cache, id) catch null;
    }

    pub fn poll(self: *Reader, io: std.Io, root: Text, s: *const Session, id: Text) void {
        if (self.job) |*job| {
            if (!self.done.load(.acquire)) return;
            const result = job.await(io);
            self.job = null;
            self.failed = result == null;
            if (result) |messages| {
                self.messages.deinit();
                self.messages = messages;
            }
        }
        if (self.dirty) {
            self.dirty = false;
            self.done.store(false, .monotonic);
            self.job = io.concurrent(run, .{ self, io, Cache{ .root = root, .session = s }, id }) catch {
                self.failed = true;
                return;
            };
        }
    }
    pub fn deinit(self: *Reader, io: std.Io) void {
        if (self.job) |*job| if (job.cancel(io)) |result| {
            var messages = result;
            messages.deinit();
        };
        self.messages.deinit();
        self.* = .{};
    }
};

test "Matrix numeric timestamps survive decoding and encrypted content stays hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const item = (try message(arena.allocator(),
        \\{"type":"m.room.encrypted","sender":"@test:example.org","origin_server_ts":3720000,"content":{}}
    )).?;
    try std.testing.expectEqualStrings("01:02", item.time);
    try std.testing.expectEqualStrings("Encrypted message", item.body);
}
