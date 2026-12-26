//! Reads the packets of an Ogg Opus file in memory (RFC 3533 and RFC 7845), also of chained ones, and
//! writes such files.
//!
//! A page that is damaged or missing leaves a gap of its length, which the caller fills with silence, so
//! that everything after it keeps its time. If the first pages of sound are missing, the clip begins
//! after them. All times are samples at 48 kHz.
const std = @import("std");
const OggOpus = @This();
const Text = []const u8;

pub const Error = error{ Unsupported, OutOfMemory };
pub const Head = struct { channels: u8, pre_skip: u16, gain_q8: i16 };
pub const Packet = struct {
    /// Valid until the next call.
    data: Text,
    head: Head,
    /// The first one of a stream, which needs a new decoder.
    first: bool,
    /// Missing before this one.
    gap: u64,
    /// The packet is too long to be sound. `data` is its beginning.
    too_long: bool,
};

/// What RFC 6716 allows for 48 frames, with their lengths.
const max_packet = 61298;
/// Six hours in a page for each packet of 20 ms. Usually a page holds a second.
const max_pages = 1 << 20;
const max_links = 1024;
const max_length: u64 = 24 * 60 * 60 * 48000;
/// Opus needs 80 ms to settle after a jump.
const preroll = 3840;

const Link = struct { head: Head, first: usize, last: usize = 0, start: i64 = 0, begin: u64 = 0, length: u64 = 0 };
const Page = struct { granule: i64, sequence: u32, continued: bool, lacing: Text, body: Text };

links: []Link,
pages: []Page,
link: usize = 0,
page: usize = 0,
segment: usize = 0,
offset: usize = 0,
first: bool = true,
/// Where the next packet begins.
cursor: i64 = 0,
/// The last page whose time was compared.
timed: ?usize = null,
buffer: [max_packet]u8 = undefined,

/// `arena` keeps an index of `bytes`, and both have to stay.
pub fn init(arena: std.mem.Allocator, bytes: Text) Error!OggOpus {
    var pages: std.ArrayList(Page) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var serial: ?u32 = null;
    var at: usize = 0;
    while (std.mem.findPos(u8, bytes, at, "OggS")) |found| {
        const rest = bytes[found..];
        at = found + 4;
        const len = pageLength(rest) orelse continue;
        if (checksum(rest[0..len]) != std.mem.readInt(u32, rest[22..26], .little)) continue;
        at = found + len;
        const lacing = rest[27..][0..rest[26]];
        const body = rest[27 + lacing.len .. len];
        const id = std.mem.readInt(u32, rest[14..18], .little);
        const granule = std.mem.readInt(i64, rest[6..14], .little);
        if (rest[5] & 2 != 0) {
            // Other streams, such as a picture, are left out.
            const head = try parseHead(body) orelse continue;
            if (links.items.len > 0) links.items[links.items.len - 1].last = pages.items.len;
            if (links.items.len == max_links) return error.Unsupported;
            serial = id;
            try links.append(arena, .{ .head = head, .first = pages.items.len });
        } else if (serial == id and granule < 1 << 62) {
            if (pages.items.len == max_pages) return error.Unsupported;
            try pages.append(arena, .{
                .granule = granule,
                .sequence = std.mem.readInt(u32, rest[18..22], .little),
                .continued = rest[5] & 1 != 0,
                .lacing = lacing,
                .body = body,
            });
        }
    }
    if (links.items.len == 0) return error.Unsupported;
    links.items[links.items.len - 1].last = pages.items.len;
    var self: OggOpus = .{ .links = links.items, .pages = pages.items };
    var begin: u64 = 0;
    for (self.links, 0..) |*link, index| {
        self.measure(link, index);
        link.begin = begin;
        begin += link.length;
        if (begin > max_length) return error.Unsupported;
    }
    self.rewind(0);
    return self;
}

fn pageLength(bytes: Text) ?usize {
    if (bytes.len < 27 or bytes[4] != 0) return null;
    var len = 27 + @as(usize, bytes[26]);
    if (bytes.len < len) return null;
    for (bytes[27..len]) |n| len += n;
    return if (bytes.len < len) null else len;
}

/// Of a page, as if its own checksum were 0.
fn checksum(page: Text) u32 {
    var crc: std.hash.crc.@"CRC-32/CKSUM" = .init();
    crc.update(page[0..22]);
    crc.update(&.{ 0, 0, 0, 0 });
    crc.update(page[26..]);
    return ~crc.final();
}

fn parseHead(packet: Text) Error!?Head {
    if (packet.len < 19 or !std.mem.startsWith(u8, packet, "OpusHead")) return null;
    // Mapping 0 is mono or stereo. The others are surround.
    if (packet[8] & 0xf0 != 0 or packet[18] != 0 or packet[9] == 0 or packet[9] > 2) return error.Unsupported;
    return .{ .channels = packet[9], .pre_skip = std.mem.readInt(u16, packet[10..12], .little), .gain_q8 = std.mem.readInt(i16, packet[16..18], .little) };
}

/// Finds the first and the last sample. A stream can begin later than 0.
fn measure(self: *OggOpus, link: *Link, index: usize) void {
    self.rewind(index);
    var before: i64 = 0;
    while (self.read()) |packet| {
        before += samples(packet.data);
        const page = self.pages[self.page];
        if (page.granule < 0 or self.segment != lastEnd(page)) continue;
        link.start = @max(0, page.granule - before);
        break;
    }
    var end: i64 = 0;
    for (self.pages[link.first..link.last]) |page| if (page.granule >= 0 and lastEnd(page) > 0) {
        end = page.granule;
    };
    link.length = @intCast(@max(0, end - link.start - link.head.pre_skip));
}

/// The segment after the last packet that ends on the page.
fn lastEnd(page: Page) usize {
    var i = page.lacing.len;
    while (i > 0 and page.lacing[i - 1] == 255) i -= 1;
    return i;
}

/// Of a packet. A broken one has none.
pub fn samples(packet: Text) u32 {
    if (packet.len == 0) return 0;
    const config = packet[0] >> 3;
    const frame: u32 = switch (config) {
        0...11 => ([_]u32{ 480, 960, 1920, 2880 })[config & 3],
        12...15 => @as(u32, 480) << @intCast(config & 1),
        else => @as(u32, 120) << @intCast(config & 3),
    };
    const count: u32 = switch (packet[0] & 3) {
        0 => 1,
        1, 2 => 2,
        else => if (packet.len < 2) 0 else packet[1] & 63,
    };
    return if (frame * count > 5760) 0 else frame * count;
}

/// Goes to the first sound of a stream.
fn rewind(self: *OggOpus, link: usize) void {
    self.link = link;
    self.jump(self.links[link].first, 0, self.links[link].start);
    const tags = if (self.read()) |packet| std.mem.startsWith(u8, packet.data, "OpusTags") else false;
    if (!tags) self.jump(self.links[link].first, 0, self.links[link].start);
    self.cursor = self.links[link].start;
    self.timed = null;
    self.first = true;
}

fn jump(self: *OggOpus, page: usize, segment: usize, cursor: i64) void {
    self.page = page;
    self.segment = segment;
    self.offset = 0;
    if (segment > 0) for (self.pages[page].lacing[0..segment]) |n| {
        self.offset += n;
    };
    self.cursor = cursor;
    self.timed = null;
    self.first = true;
}

pub fn length(self: *const OggOpus) u64 {
    const last = self.links[self.links.len - 1];
    return last.begin + last.length;
}

/// How much of the current stream there is to hear.
pub fn linkLength(self: *const OggOpus) u64 {
    return self.links[self.link].length;
}

/// Goes to a packet before `target`, which is at most the length. The caller drops the first `skip`
/// samples, also of a gap, and `left` follow in this stream.
pub fn seek(self: *OggOpus, target: u64) struct { skip: u64, left: u64 } {
    var index = self.links.len - 1;
    while (index > 0 and self.links[index].begin > target) index -= 1;
    const link = self.links[index];
    const within = @min(target - link.begin, link.length);
    const wanted = link.start + link.head.pre_skip + @as(i64, @intCast(within));
    self.rewind(index);
    var from: ?usize = null;
    for (self.pages[link.first..link.last], link.first..) |page, i| {
        if (page.granule <= link.start or lastEnd(page) == 0) continue;
        if (page.granule > wanted - preroll) break;
        from = i;
    }
    if (from) |i| self.jump(i, lastEnd(self.pages[i]), self.pages[i].granule);
    return .{ .skip = @intCast(@max(0, wanted - self.cursor)), .left = link.length - within };
}

pub fn next(self: *OggOpus) ?Packet {
    while (true) {
        if (self.read()) |packet| return packet;
        if (self.link + 1 == self.links.len) return null;
        self.rewind(self.link + 1);
    }
}

/// The next packet of this stream.
fn read(self: *OggOpus) ?Packet {
    const link = self.links[self.link];
    var used: usize = 0;
    var too_long = false;
    // The beginning of the packet is missing.
    var headless = false;
    while (self.page < link.last) {
        const page = self.pages[self.page];
        if (self.segment == 0) {
            const follows = self.page > link.first and self.pages[self.page - 1].sequence +% 1 == page.sequence;
            if (!page.continued or !follows or used == 0) {
                used = 0;
                too_long = false;
                headless = page.continued;
            }
        }
        while (self.segment < page.lacing.len) {
            const n = page.lacing[self.segment];
            if (used + n > max_packet) too_long = true;
            if (!headless and !too_long) {
                @memcpy(self.buffer[used..][0..n], page.body[self.offset..][0..n]);
                used += n;
            }
            self.offset += n;
            self.segment += 1;
            if (n == 255) continue;
            if (headless) {
                headless = false;
                continue;
            }
            const data = self.buffer[0..used];
            const gap = self.gapBefore(page, data);
            self.cursor += @as(i64, @intCast(gap)) + samples(data);
            defer self.first = false;
            return .{ .data = data, .head = link.head, .first = self.first, .gap = gap, .too_long = too_long };
        }
        self.page += 1;
        self.segment = 0;
        self.offset = 0;
    }
    return null;
}

/// A page says when its last packet ends. If its first one begins later than expected, something is
/// missing.
fn gapBefore(self: *OggOpus, page: Page, packet: Text) u64 {
    if (page.granule < 0 or self.timed == self.page) return 0;
    self.timed = self.page;
    var begin = page.granule - samples(packet);
    var at = self.offset;
    var start = at;
    for (page.lacing[self.segment..]) |n| {
        at += n;
        if (n == 255) continue;
        begin -= samples(page.body[start..at]);
        start = at;
    }
    return @min(max_length, @as(u64, @intCast(@max(0, begin - self.cursor))));
}

/// Gives every page a valid checksum again.
pub fn repair(bytes: []u8) void {
    var at: usize = 0;
    while (std.mem.findPos(u8, bytes, at, "OggS")) |found| {
        const page = bytes[found..];
        const len = pageLength(page) orelse {
            at = found + 4;
            continue;
        };
        std.mem.writeInt(u32, page[22..26], checksum(page[0..len]), .little);
        at = found + len;
    }
}

/// What `write` takes: packets of 20 ms.
pub const written_packet = 960;

/// A mono file of the packets in `data`, one for each of `lengths`. An encoder starts `pre_skip` samples
/// late, so the packets have to last that much longer than the `heard` samples.
pub fn write(gpa: std.mem.Allocator, pre_skip: u16, heard: u64, lengths: []const u16, data: Text) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var head = "OpusHead\x01\x01\x00\x00\x80\xbb\x00\x00\x00\x00\x00".*;
    std.mem.writeInt(u16, head[10..12], pre_skip, .little);
    try appendPage(gpa, &out, .{ .flags = 2, .granule = 0, .sequence = 0 }, &.{head.len}, &head);
    const tags = "OpusTags\x06\x00\x00\x00Zatrix\x00\x00\x00\x00";
    try appendPage(gpa, &out, .{ .granule = 0, .sequence = 1 }, &.{tags.len}, tags);
    var sequence: u32 = 2;
    var index: usize = 0;
    var at: usize = 0;
    while (index < lengths.len) : (sequence += 1) {
        var lacing: [255]u8 = @splat(255);
        var segments: usize = 0;
        const from = at;
        // A second for each page.
        const end = @min(lengths.len, index + 50);
        while (index < end) : (index += 1) {
            const last = segments + lengths[index] / 255;
            if (last >= lacing.len) break;
            lacing[last] = @intCast(lengths[index] % 255);
            segments = last + 1;
            at += lengths[index];
        }
        const is_last = index == lengths.len;
        try appendPage(gpa, &out, .{
            .flags = if (is_last) 4 else 0,
            .granule = @intCast(if (is_last) pre_skip + heard else index * written_packet),
            .sequence = sequence,
        }, lacing[0..segments], data[from..at]);
    }
    return out.toOwnedSlice(gpa);
}

const PageHead = struct { flags: u8 = 0, granule: i64, serial: u32 = 1, sequence: u32 };

fn appendPage(gpa: std.mem.Allocator, out: *std.ArrayList(u8), head: PageHead, lacing: Text, body: Text) !void {
    const at = out.items.len;
    var bytes = "OggS\x00".* ++ @as([22]u8, @splat(0));
    bytes[5] = head.flags;
    std.mem.writeInt(i64, bytes[6..14], head.granule, .little);
    std.mem.writeInt(u32, bytes[14..18], head.serial, .little);
    std.mem.writeInt(u32, bytes[18..22], head.sequence, .little);
    bytes[26] = @intCast(lacing.len);
    for ([_]Text{ &bytes, lacing, body }) |part| try out.appendSlice(gpa, part);
    const page = out.items[at..];
    std.mem.writeInt(u32, page[22..26], checksum(page), .little);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Writes files whose packets have a valid first byte, a number, and no sound.
const Writer = struct {
    out: std.ArrayList(u8) = .empty,
    serial: u32 = 1,
    sequence: u32 = 0,
    granule: i64 = 0,
    count: u8 = 0,

    const gpa = std.testing.allocator;

    fn page(self: *Writer, flags: u8, granule: i64, lacing: Text, body: Text) !void {
        try appendPage(gpa, &self.out, .{ .flags = flags, .granule = granule, .serial = self.serial, .sequence = self.sequence }, lacing, body);
        self.sequence += 1;
    }

    fn head(self: *Writer, pre_skip: u16, tags: usize) !void {
        var packet = "OpusHead\x01\x01\x00\x00\x80\xbb\x00\x00\x00\x00\x00".*;
        std.mem.writeInt(u16, packet[10..12], pre_skip, .little);
        self.sequence = 0;
        self.granule = 0;
        try self.page(2, 0, &.{packet.len}, &packet);
        const body = try gpa.alloc(u8, tags);
        defer gpa.free(body);
        @memset(body, 'x');
        @memcpy(body[0..8], "OpusTags");
        var at: usize = 0;
        while (at <= tags) {
            var lacing: [255]u8 = @splat(255);
            const n: usize = @min(255, (tags - at) / 255 + 1);
            const len = @min(n * 255, tags - at);
            if (at + n * 255 > tags) lacing[n - 1] = @intCast((tags - at) % 255);
            try self.page(if (at > 0) 1 else 0, 0, lacing[0..n], body[at..][0..len]);
            if (lacing[n - 1] < 255) break;
            at += len;
        }
    }

    /// Packets of 20 ms.
    fn sound(self: *Writer, packets: usize) !void {
        var body: [255 * 2]u8 = undefined;
        for (0..packets) |i| {
            body[i * 2 ..][0..2].* = .{ 1 << 3, self.count };
            self.count += 1;
        }
        self.granule += @intCast(960 * packets);
        const twos: [255]u8 = @splat(2);
        try self.page(0, self.granule, twos[0..packets], body[0 .. packets * 2]);
    }

    fn open(self: *Writer, arena: std.mem.Allocator) !OggOpus {
        return .init(arena, self.out.items);
    }
};

/// Where each numbered packet begins, and the end.
fn times(ogg: *OggOpus, out: []?u64) u64 {
    @memset(out, null);
    var at: u64 = 0;
    while (ogg.next()) |packet| {
        at += packet.gap;
        if (packet.data.len == 2) out[packet.data[1]] = at;
        at += samples(packet.data);
    }
    return at;
}

test "a lost or damaged page leaves a gap, and the rest keeps its time" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var file: Writer = .{};
    defer file.out.deinit(Writer.gpa);
    try file.head(312, 100);
    var marks: [5]usize = undefined;
    for (&marks) |*mark| {
        mark.* = file.out.items.len;
        try file.sound(3);
    }
    var seen: [15]?u64 = undefined;
    var whole = try file.open(arena.allocator());
    try expectEqual(15 * 960 - 312, whole.length());
    try expectEqual(15 * 960, times(&whole, &seen));
    for (seen, 0..) |at, i| try expectEqual(i * 960, at.?);
    // One bit is wrong, and the checksum shows it.
    file.out.items[marks[2] + 31] ^= 1;
    var damaged = try file.open(arena.allocator());
    try expectEqual(15 * 960 - 312, damaged.length());
    try expectEqual(15 * 960, times(&damaged, &seen));
    for (seen, 0..) |at, i| try expectEqual(if (i / 3 == 2) null else @as(?u64, i * 960), at);
    file.out.replaceRangeAssumeCapacity(marks[2], marks[3] - marks[2], "");
    var lost = try file.open(arena.allocator());
    try expectEqual(15 * 960, times(&lost, &seen));
    for (seen, 0..) |at, i| try expectEqual(if (i / 3 == 2) null else @as(?u64, i * 960), at);
}

test "a packet over several pages is joined, but not across a lost one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var file: Writer = .{};
    defer file.out.deinit(Writer.gpa);
    try file.head(0, 20);
    var body: [600]u8 = @splat(7);
    body[0] = 1 << 3;
    try file.page(0, -1, &.{255}, body[0..255]);
    const middle = file.out.items.len;
    try file.page(1, -1, &.{255}, body[255..510]);
    const last = file.out.items.len;
    try file.page(1, 960, &.{90}, body[510..600]);
    var whole = try file.open(arena.allocator());
    try std.testing.expectEqualSlices(u8, &body, whole.next().?.data);
    try expect(whole.next() == null);
    file.out.replaceRangeAssumeCapacity(middle, last - middle, "");
    var lost = try file.open(arena.allocator());
    try expect(lost.next() == null);
}

test "comments of any size are not taken for sound, nor sound for comments" {
    for ([_]usize{ 8, 254, 255, 510, 70_000, 200_000 }) |tags| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var file: Writer = .{};
        defer file.out.deinit(Writer.gpa);
        try file.head(0, tags);
        try file.sound(2);
        var seen: [2]?u64 = undefined;
        var ogg = try file.open(arena.allocator());
        try expectEqual(2 * 960, times(&ogg, &seen));
        try expectEqual(0, seen[0]);
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var file: Writer = .{};
    defer file.out.deinit(Writer.gpa);
    try file.head(0, 20);
    // Without the page of the comments.
    const start = std.mem.findPos(u8, file.out.items, 4, "OggS").?;
    file.out.shrinkRetainingCapacity(start);
    try file.sound(2);
    var seen: [2]?u64 = undefined;
    var ogg = try file.open(arena.allocator());
    try expectEqual(2 * 960, times(&ogg, &seen));
}

test "chained streams follow each other, and a place is found in each" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var file: Writer = .{};
    defer file.out.deinit(Writer.gpa);
    for (0..3) |i| {
        file.serial = @intCast(i + 1);
        try file.head(100, 20);
        for (0..10) |_| try file.sound(2);
    }
    const each = 20 * 960 - 100;
    var ogg = try file.open(arena.allocator());
    try expectEqual(3 * each, ogg.length());
    for ([_]u64{ 0, 1, 5000, each - 1, each, each + 4000, 2 * each + 12_345, 3 * each }) |target| {
        const place = ogg.seek(target);
        const link: u64 = @min(2, target / each);
        const packet = ogg.next();
        try expectEqual(each - (target - link * each), place.left);
        // Where the packet begins, and what is dropped, add up to the target.
        if (packet) |p| {
            const at = (p.data[1] - link * 20) * @as(u64, 960);
            try expectEqual(target - link * each + 100, at + place.skip);
            try expect(p.first);
            try expect(at == 0 or place.skip >= preroll);
        }
    }
}

test "long packets count, and impossible ones do not" {
    // Three frames of 20 ms, two of 60 ms, and six of 20 ms.
    try expectEqual(2880, samples(&.{ 1 << 3 | 3, 3 }));
    try expectEqual(5760, samples(&.{3 << 3 | 1}));
    try expectEqual(5760, samples(&.{ 1 << 3 | 3, 6 }));
    try expectEqual(120, samples(&.{16 << 3}));
    try expectEqual(0, samples(&.{ 1 << 3 | 3, 7 }));
    try expectEqual(0, samples(&.{3}));
    try expectEqual(0, samples(""));
}

test "hostile files end soon and stay within bounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Unsupported, OggOpus.init(a, ""));
    try std.testing.expectError(error.Unsupported, OggOpus.init(a, "OggS and nothing else"));
    // Streams without sound, as many as allowed. The last one has some.
    var file: Writer = .{};
    defer file.out.deinit(Writer.gpa);
    for (0..max_links) |_| {
        try file.head(0, 20);
        try file.page(0, -1, &.{255}, &@as([255]u8, @splat(0)));
    }
    try file.sound(1);
    var ogg = try file.open(a);
    try expect(ogg.next() != null);
    try expect(ogg.next() == null);
    try file.head(0, 20);
    try std.testing.expectError(error.Unsupported, file.open(a));
    // Times that are far away, go back or are none.
    for ([_]i64{ std.math.maxInt(i64), std.math.minInt(i64), -1, 1 << 61, 5 }) |granule| {
        file.out.clearRetainingCapacity();
        try file.head(65535, 20);
        try file.sound(1);
        try file.page(0, granule, &.{1}, "\x08");
        var strange = file.open(a) catch |err| {
            try expectEqual(error.Unsupported, err);
            continue;
        };
        _ = strange.seek(strange.length());
        while (strange.next()) |packet| try expect(packet.gap <= max_length);
    }
}

test "a written file has its packets, of any size, and its length" {
    const gpa = std.testing.allocator;
    var data: [130 * 1275]u8 = undefined;
    for ([_]u16{ 1, 254, 255, 510, 1275 }) |size| for ([_]usize{ 1, 49, 50, 51, 130 }) |count| {
        errdefer std.debug.print("{d} packets of {d}\n", .{ count, size });
        var lengths: [130]u16 = @splat(size);
        @memset(&data, 0);
        for (0..count) |i| {
            data[i * size] = 1 << 3;
            if (size > 1) data[i * size + size - 1] = @intCast(i);
        }
        const heard = count * written_packet - 312 - 7;
        const bytes = try write(gpa, 312, heard, lengths[0..count], data[0 .. count * size]);
        defer gpa.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var ogg: OggOpus = try .init(arena.allocator(), bytes);
        try expectEqual(heard, ogg.length());
        for (0..count) |i| {
            const packet = ogg.next().?;
            try expectEqual(0, packet.gap);
            try std.testing.expectEqualSlices(u8, data[i * size ..][0..size], packet.data);
        }
        try expect(ogg.next() == null);
    };
}
