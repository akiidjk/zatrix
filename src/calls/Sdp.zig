//! The little that `PeerAdapter.zig` has to know of a session description and of the addresses around it.
//! WebRTC itself reads the rest.
const std = @import("std");
const Sdp = @This();
const Text = []const u8;

pub const Kind = enum { audio, video, other };
pub const Section = struct {
    kind: Kind = .other,
    /// Borrowed from the description.
    mid: Text = "",
    /// Of Opus or VP8, the only codecs that calls here use. Every WebRTC client has both.
    payload: ?u8 = null,
    /// What `a=msid` calls the stream and the track. Borrowed too.
    stream: Text = "",
    track: Text = "",
};

/// A room with an SFU has one for each sound and picture that was ever received.
pub const max_sections = 128;

list: [max_sections]Section = @splat(.{}),
len: usize = 0,

pub fn parse(text: Text) Sdp {
    var self: Sdp = .{};
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "m=")) {
            if (self.len == max_sections) break;
            self.list[self.len] = .{ .kind = if (std.mem.startsWith(u8, line, "m=audio ")) .audio else if (std.mem.startsWith(u8, line, "m=video ")) .video else .other };
            self.len += 1;
            continue;
        }
        if (self.len == 0) continue;
        const section = &self.list[self.len - 1];
        if (cut(line, "a=mid:")) |mid| section.mid = mid;
        if (cut(line, "a=msid:")) |name| {
            var words = std.mem.tokenizeScalar(u8, name, ' ');
            section.stream = words.next() orelse "";
            section.track = words.next() orelse "";
        }
        const map = cut(line, "a=rtpmap:") orelse continue;
        const codec = switch (section.kind) {
            .audio => "opus/48000",
            .video => "VP8/90000",
            .other => continue,
        };
        const space = std.mem.findScalar(u8, map, ' ') orelse continue;
        if (section.payload == null and std.ascii.startsWithIgnoreCase(map[space + 1 ..], codec)) section.payload = std.fmt.parseInt(u7, map[0..space], 10) catch null;
    }
    return self;
}

pub fn sections(self: *const Sdp) []const Section {
    return self.list[0..self.len];
}

/// The first of its kind with a codec that can be sent.
pub fn payloadOf(self: *const Sdp, kind: Kind) ?u8 {
    return for (self.sections()) |section| {
        if (section.kind == kind) if (section.payload) |payload| break payload;
    } else null;
}

pub fn indexOf(self: *const Sdp, mid: Text) ?u32 {
    return for (self.sections(), 0..) |section, index| {
        if (std.mem.eql(u8, section.mid, mid)) break @intCast(index);
    } else null;
}

fn cut(line: Text, prefix: Text) ?Text {
    return if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else null;
}

/// A candidate for the peer if only a relay may be used. Null if it tells an address of this device. One of
/// a relay has that too, as the address that it relays for, which is blanked.
pub fn relayedCandidate(out: []u8, candidate: Text) ?Text {
    if (std.mem.find(u8, candidate, " typ relay") == null) return null;
    var writer: std.Io.Writer = .fixed(out);
    var words = std.mem.splitScalar(u8, candidate, ' ');
    var blank: ?Text = null;
    var is_first = true;
    while (words.next()) |word| {
        if (!is_first) writer.writeByte(' ') catch return null;
        is_first = false;
        writer.writeAll(blank orelse word) catch return null;
        blank = if (std.mem.eql(u8, word, "raddr")) "0.0.0.0" else if (std.mem.eql(u8, word, "rport")) "9" else null;
    }
    return writer.buffered();
}

/// A description of GStreamer as the peer gets it: each part names its stream in the way that Firefox needs
/// too. With `relay_only`, its candidates are those of `relayedCandidate`. The caller frees it.
pub fn forPeerAlloc(gpa: std.mem.Allocator, sdp: Text, relay_only: bool) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var has_name = false;
    var lines = std.mem.tokenizeAny(u8, sdp, "\r\n");
    while (lines.next()) |line| {
        var buffer: [512]u8 = undefined;
        var kept = line;
        if (std.mem.startsWith(u8, line, "m=")) has_name = false;
        if (relay_only) {
            if (std.mem.startsWith(u8, line, "a=candidate:")) kept = relayedCandidate(&buffer, line) orelse continue;
            // The default address may be one of this device.
            if (std.mem.startsWith(u8, line, "c=")) kept = "c=IN IP4 0.0.0.0";
        }
        if (!has_name and std.mem.startsWith(u8, line, "a=ssrc:")) if (std.mem.find(u8, line, " msid:")) |at| {
            has_name = true;
            try out.print(gpa, "a={s}\r\n", .{line[at + 1 ..]});
        };
        try out.print(gpa, "{s}\r\n", .{kept});
    }
    return out.toOwnedSlice(gpa);
}

/// The form of GStreamer for a server of `turn:`, `turns:` or `stun:`. Null for anything else.
pub fn serverUrl(out: []u8, uri: Text, username: Text, credential: Text) ?[:0]const u8 {
    const colon = std.mem.findScalar(u8, uri, ':') orelse return null;
    const scheme = std.meta.stringToEnum(enum { turn, turns, stun }, uri[0..colon]) orelse return null;
    const question = std.mem.findScalar(u8, uri, '?') orelse uri.len;
    const host = uri[colon + 1 .. question];
    if (host.len == 0) return null;
    for (host) |char| if (!std.ascii.isAlphanumeric(char) and std.mem.findScalar(u8, "-._:[]", char) == null) return null;
    const query = uri[question..];
    if (query.len > 0 and !std.mem.eql(u8, query, "?transport=udp") and !std.mem.eql(u8, query, "?transport=tcp")) return null;
    const has_port = if (std.mem.findScalarLast(u8, host, ':')) |at| at > (std.mem.findScalarLast(u8, host, ']') orelse 0) else false;
    var writer: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
    write(&writer, scheme == .stun, @tagName(scheme), host, if (has_port) "" else if (scheme == .turns) ":5349" else ":3478", query, username, credential) catch return null;
    const len = writer.buffered().len;
    out[len] = 0;
    return out[0..len :0];
}

fn write(writer: *std.Io.Writer, is_stun: bool, scheme: Text, host: Text, port: Text, query: Text, username: Text, credential: Text) !void {
    try writer.print("{s}://", .{scheme});
    if (!is_stun) {
        try std.Uri.Component.percentEncode(writer, username, isPlain);
        try writer.writeByte(':');
        try std.Uri.Component.percentEncode(writer, credential, isPlain);
        try writer.writeByte('@');
    }
    try writer.print("{s}{s}{s}", .{ host, port, if (is_stun) "" else query });
}

fn isPlain(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or std.mem.findScalar(u8, "-._~", char) != null;
}

const testing = std.testing;

test "the codecs and names of an offer are found, whatever numbers it uses" {
    const offer = Sdp.parse("v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 9 109\r\na=mid:a\r\na=rtpmap:9 G722/8000/1\r\na=rtpmap:109 opus/48000/2\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:d\r\nm=video 9 UDP/TLS/RTP/SAVPF 126 120\r\na=mid:v\r\na=rtpmap:126 H264/90000\r\na=rtpmap:120 VP8/90000\r\n");
    try testing.expectEqual(3, offer.len);
    try testing.expectEqual(109, offer.payloadOf(.audio).?);
    try testing.expectEqual(120, offer.payloadOf(.video).?);
    try testing.expectEqual(2, offer.indexOf("v").?);
    try testing.expectEqual(null, offer.indexOf("x"));
    const named = Sdp.parse("m=audio 9 x 1\r\na=msid:PA_1 TR_2\r\nm=video 9 x 1\r\na=msid:-\r\n");
    try testing.expectEqualStrings("PA_1", named.list[0].stream);
    try testing.expectEqualStrings("TR_2", named.list[0].track);
    try testing.expectEqualStrings("", named.list[1].track);
    const odd = Sdp.parse("a=mid:lost\nm=audio\na=rtpmap:300 opus/48000\na=rtpmap:\nm=video 9 x 1\na=rtpmap:1 VP9/90000");
    try testing.expectEqual(null, odd.payloadOf(.audio));
    try testing.expectEqual(null, odd.payloadOf(.video));
}

test "with only a relay no address of this device leaves it" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqual(null, relayedCandidate(&buffer, "candidate:1 1 UDP 1 192.0.2.7 5000 typ host"));
    try testing.expectEqual(null, relayedCandidate(&buffer, "candidate:1 1 UDP 1 198.51.100.1 5000 typ srflx raddr 192.0.2.7 rport 5000"));
    const relayed = "candidate:1 1 UDP 1 203.0.113.5 6000 typ relay raddr 0.0.0.0 rport 9";
    try testing.expectEqualStrings(relayed, relayedCandidate(&buffer, "candidate:1 1 UDP 1 203.0.113.5 6000 typ relay raddr 192.0.2.7 rport 5000").?);
    const sdp = try forPeerAlloc(testing.allocator, "v=0\r\nc=IN IP4 192.0.2.7\r\na=candidate:1 1 UDP 1 192.0.2.7 5000 typ host\r\na=candidate:1 1 UDP 1 203.0.113.5 6000 typ relay raddr 192.0.2.7 rport 5000\r\n", true);
    defer testing.allocator.free(sdp);
    try testing.expectEqualStrings("v=0\r\nc=IN IP4 0.0.0.0\r\na=" ++ relayed ++ "\r\n", sdp);
}

test "every part of a description names its stream once" {
    const sdp = try forPeerAlloc(testing.allocator, "v=0\r\nm=audio\r\na=ssrc:1 msid:s a\r\na=ssrc:1 cname:x\r\nm=video\r\na=ssrc:2 msid:s b\r\na=ssrc:3 msid:s b\r\nc=IN IP4 192.0.2.7\r\n", false);
    defer testing.allocator.free(sdp);
    try testing.expectEqualStrings("v=0\r\nm=audio\r\na=msid:s a\r\na=ssrc:1 msid:s a\r\na=ssrc:1 cname:x\r\nm=video\r\na=msid:s b\r\na=ssrc:2 msid:s b\r\na=ssrc:3 msid:s b\r\nc=IN IP4 192.0.2.7\r\n", sdp);
}

test "servers of the homeserver become addresses with safe credentials" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("turn://17%3A%40me:a%2Fb%2B%3D@turn.example.org:3478?transport=udp", serverUrl(&buffer, "turn:turn.example.org?transport=udp", "17:@me", "a/b+=").?);
    try testing.expectEqualStrings("turns://u:p@[2001:db8::1]:5349", serverUrl(&buffer, "turns:[2001:db8::1]", "u", "p").?);
    try testing.expectEqualStrings("stun://stun.example.org:19302", serverUrl(&buffer, "stun:stun.example.org:19302", "u", "p").?);
    for ([_]Text{ "", "turn:", "http://x", "turn:a@b", "turn:a/b", "turn:a?transport=sctp", "stuns:a" }) |bad| try testing.expectEqual(null, serverUrl(&buffer, bad, "", ""));
}
