//! A client for WebSocket (RFC 6455) over the HTTP client of the standard library: binary messages, no
//! extensions, and no redirects, which would take the token to another server.
//!
//! One thread reads. Any thread writes.
const std = @import("std");
const WebSocket = @This();
const Io = std.Io;
const Text = []const u8;

pub const max_message = 4 * 1024 * 1024;

const Opcode = enum(u4) { continuation, text, binary, close = 8, ping, pong, _ };

io: Io,
client: *std.http.Client,
connection: *std.http.Client.Connection,
write_mutex: Io.Mutex = .init,

/// The caller frees nothing of `url` or `token` until this returns, and keeps `client` until `deinit`.
pub fn connect(client: *std.http.Client, url: Text, token: Text) !WebSocket {
    const uri = try std.Uri.parse(url);
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "wss") and !std.ascii.eqlIgnoreCase(uri.scheme, "ws")) return error.UnsupportedUriScheme;
    var random: [16]u8 = undefined;
    client.io.random(&random);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &random);
    const authorization = try std.fmt.allocPrint(client.allocator, "Bearer {s}", .{token});
    defer {
        std.crypto.secureZero(u8, authorization);
        client.allocator.free(authorization);
    }
    if (std.mem.findAny(u8, authorization, "\r\n") != null) return error.InvalidToken;
    var request = try client.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .{ .override = "Zatrix" }, .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit, .authorization = .{ .override = authorization } },
        .extra_headers = &.{
            .{ .name = "Upgrade", .value = "websocket" },
            .{ .name = "Sec-WebSocket-Version", .value = "13" },
            .{ .name = "Sec-WebSocket-Key", .value = &key },
        },
    });
    defer request.deinit();
    try request.sendBodiless();
    const response = try request.receiveHead(&.{});
    // Whatever else comes is not read, as there may be no end to it.
    request.reader.state = .closing;
    if (response.head.status != .switching_protocols) return if (response.head.status.class() == .client_error) error.Refused else error.NoWebSocket;
    var headers = response.head.iterateHeaders();
    var is_accepted = false;
    var is_upgrade = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-accept")) is_accepted = std.mem.eql(u8, header.value, &acceptOf(&key));
        if (std.ascii.eqlIgnoreCase(header.name, "upgrade")) is_upgrade = std.ascii.eqlIgnoreCase(header.value, "websocket");
        // None was asked for.
        if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-extensions")) return error.NoWebSocket;
    }
    if (!is_accepted or !is_upgrade) return error.NoWebSocket;
    defer request.connection = null;
    return .{ .io = client.io, .client = client, .connection = request.connection.? };
}

/// The answer that proves that a server knows what a WebSocket is.
pub fn acceptOf(key: Text) [28]u8 {
    var sha: std.crypto.hash.Sha1 = .init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// After the last read and write.
pub fn deinit(self: *WebSocket) void {
    self.connection.closing = true;
    self.client.connection_pool.release(self.connection, self.io);
    self.* = undefined;
}

/// The next message, which replaces that in `out`. Answers pings by itself. Any error is the end.
pub fn read(self: *WebSocket, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    var is_inside = false;
    while (true) {
        const head = try self.take(2);
        const opcode: Opcode = @fromBackingInt(@intCast(head[0] & 0xf));
        const is_last = head[0] & 0x80 != 0;
        // No extension was agreed on, and a server never masks.
        if (head[0] & 0x70 != 0 or head[1] & 0x80 != 0) return error.InvalidFrame;
        const len: u64 = switch (head[1]) {
            126 => std.mem.readInt(u16, &try self.take(2), .big),
            127 => std.mem.readInt(u64, &try self.take(8), .big),
            else => |short| short,
        };
        switch (opcode) {
            .ping, .pong, .close => {
                if (len > 125 or !is_last) return error.InvalidFrame;
                var buffer: [125]u8 = undefined;
                const payload = buffer[0..@intCast(len)];
                try self.readAll(payload);
                if (opcode == .close) return error.Closed;
                if (opcode == .ping) try self.writeFrame(.pong, payload);
            },
            .binary, .continuation => {
                if ((opcode == .continuation) != is_inside) return error.InvalidFrame;
                is_inside = true;
                if (len > max_message - out.items.len) return error.MessageTooLong;
                try self.readAll(try out.addManyAsSlice(gpa, @intCast(len)));
                if (is_last) return;
            },
            // This protocol has no text.
            .text, _ => return error.InvalidFrame,
        }
    }
}

fn take(self: *WebSocket, comptime len: usize) ![len]u8 {
    var bytes: [len]u8 = undefined;
    try self.readAll(&bytes);
    return bytes;
}

fn readAll(self: *WebSocket, out: []u8) !void {
    const in = self.connection.reader();
    var rest = out;
    while (rest.len > 0) {
        if (in.bufferedLen() == 0) try self.fill(in);
        const len = @min(rest.len, in.bufferedLen());
        @memcpy(rest[0..len], in.buffered()[0..len]);
        in.toss(len);
        rest = rest[len..];
    }
}

/// Reading a record of TLS can change the keys for writing, so nobody may write meanwhile. The wait for the
/// record comes before that, or a silent server would block all writers.
fn fill(self: *WebSocket, in: *Io.Reader) !void {
    const tls = std.crypto.tls;
    if (self.connection.protocol == .plain) return in.fillMore();
    // The server said that it is done, but may keep the connection open.
    if (@as(*const tls.Client, @alignCast(@fieldParentPtr("reader", in))).eof()) return error.EndOfStream;
    const raw = &self.connection.stream_reader.interface;
    const len = std.mem.readInt(u16, (try raw.peek(tls.record_header_len))[3..5], .big);
    if (len > tls.max_ciphertext_len) return error.InvalidFrame;
    _ = try raw.peek(tls.record_header_len + len);
    self.write_mutex.lockUncancelable(self.io);
    defer self.write_mutex.unlock(self.io);
    try in.fillMore();
}

pub fn write(self: *WebSocket, message: Text) !void {
    return self.writeFrame(.binary, message);
}

pub fn writeClose(self: *WebSocket) !void {
    return self.writeFrame(.close, "\x03\xe8");
}

fn writeFrame(self: *WebSocket, opcode: Opcode, payload: Text) !void {
    self.write_mutex.lockUncancelable(self.io);
    defer self.write_mutex.unlock(self.io);
    const out = self.connection.writer();
    try out.writeByte(0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len < 126) {
        try out.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try out.writeByte(0x80 | 126);
        try out.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try out.writeByte(0x80 | 127);
        try out.writeInt(u64, payload.len, .big);
    }
    // It protects proxies from what a web page can make a browser send.
    var mask: [4]u8 = undefined;
    self.io.random(&mask);
    try out.writeAll(&mask);
    var done: usize = 0;
    var chunk: [1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    while (done < payload.len) {
        const part = payload[done..@min(payload.len, done + chunk.len)];
        for (part, chunk[0..part.len], 0..) |byte, *masked, index| masked.* = byte ^ mask[index % 4];
        try out.writeAll(chunk[0..part.len]);
        done += part.len;
    }
    try self.connection.flush();
}

test "the answer of the example in RFC 6455" {
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptOf("dGhlIHNhbXBsZSBub25jZQ=="));
}
