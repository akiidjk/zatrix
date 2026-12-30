//! The dialog that writes the messages of a room, as this device has them, to a file that other
//! programs can read. Names, texts and IDs are untrusted, so each format escapes them.
const std = @import("std");
const matrix = @import("matrix");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const session_mod = @import("../session.zig");
const Dialog = @import("Dialog.zig");
const ExportChat = @This();
const Text = []const u8;
const Failure = Inbox.Action.Failure.Kind;
const gpa = std.heap.c_allocator;

pub const Format = enum { html, txt, json };
pub const Scope = enum { loaded, last_100, last_1000, all };

pub const Env = struct {
    io: std.Io,
    root: Text,
    session: *const matrix.auth.Session,
    worker: *Inbox.Worker,
    rooms: []const Inbox.Room,
    /// The limit of the timeline if it shows this room.
    loaded: ?usize,
};

/// What the job reads. It owns everything, as rooms and session change meanwhile.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    key: Inbox.CacheKey,
    crypto: *Inbox.Crypto,
    range: Inbox.Reader.Range,
    path: Text,
    format: Format,
    room: Room,
};

/// How a file describes the room.
pub const Room = struct {
    id: Text,
    title: Text,
    encrypted: bool = false,
    members: []const Inbox.RoomMember = &.{},
    /// Adds user and event IDs and times.
    metadata: bool = true,
};

pub const Counts = struct { messages: usize = 0, unreadable: usize = 0 };
const Result = union(enum) { done: Counts, failed: Failure };

/// The room whose dialog is open.
room: ?[]u8 = null,
format: Format = .html,
scope: Scope = .last_1000,
metadata: bool = true,
job: ?*Job = null,
future: ?std.Io.Future(Result) = null,
is_finished: std.atomic.Value(bool) = .init(false),
result: ?Result = null,
/// There is no dialog to choose a file with.
no_picker: bool = false,

pub fn isOpen(self: *const ExportChat) bool {
    return self.room != null;
}

/// `is_shown` is whether the timeline shows this room.
pub fn open(self: *ExportChat, io: std.Io, c: *ui.Context, room: Text, is_shown: bool) void {
    const copy = gpa.dupe(u8, room) catch return;
    self.close(io);
    self.room = copy;
    self.scope = if (is_shown) .loaded else .last_1000;
    c.changed = true;
}

/// Also stops an export that still runs, which then leaves no file.
pub fn close(self: *ExportChat, io: std.Io) void {
    if (self.future) |*future| _ = future.cancel(io);
    self.endJob();
    if (self.room) |id| gpa.free(id);
    self.* = .{ .format = self.format, .metadata = self.metadata };
}

fn endJob(self: *ExportChat) void {
    self.future = null;
    const job = self.job orelse return;
    self.job = null;
    job.arena.deinit();
    gpa.destroy(job);
}

/// Starts to write the file, and replaces the one that is there. `view` tells how it goes.
pub fn exportToPath(self: *ExportChat, env: Env, path: Text) void {
    if (self.future != null) return;
    self.result = null;
    self.no_picker = false;
    self.start(env, path) catch |err| {
        self.endJob();
        self.result = .{ .failed = if (err == error.RoomGone) .not_found else .internal };
    };
}

fn start(self: *ExportChat, env: Env, path: Text) !void {
    const room = find(env.rooms, self.room.?) orelse return error.RoomGone;
    const job = try gpa.create(Job);
    self.job = job;
    job.* = .{
        .arena = .init(session_mod.zeroing_gpa),
        .key = undefined,
        .crypto = &env.worker.crypto,
        .range = switch (self.scope) {
            .loaded => .{ .window = env.loaded orelse Inbox.Reader.default_page_size },
            .last_100 => .{ .messages = 100 },
            .last_1000 => .{ .messages = 1000 },
            .all => .all,
        },
        .path = "",
        .format = self.format,
        .room = undefined,
    };
    const a = job.arena.allocator();
    job.key = try Inbox.Action.clone(a, try Inbox.CacheKey.fromSession(env.root, env.session));
    job.path = try a.dupe(u8, path);
    job.room = try Inbox.Action.clone(a, Room{ .id = room.id, .title = room.title, .encrypted = room.encrypted, .members = room.members, .metadata = self.metadata });
    self.is_finished.store(false, .monotonic);
    self.future = try env.io.concurrent(run, .{ self, env.io, job });
}

fn run(self: *ExportChat, io: std.Io, job: *const Job) Result {
    defer self.is_finished.store(true, .release);
    var messages = Inbox.Reader.readRange(io, job.key, job.room.id, job.range, job.crypto) catch |err| return .{ .failed = switch (err) {
        error.Canceled => .canceled,
        error.OutOfMemory => .internal,
        else => .storage,
    } };
    defer messages.deinit();
    const last: usize = if (job.range == .messages) job.range.messages else std.math.maxInt(usize);
    return .{ .done = save(io, job, lastStored(messages.items, last)) catch |err| return .{ .failed = if (err == error.Canceled) .canceled else .file } };
}

/// The end of the list that has `count` messages of the server, or all of it.
fn lastStored(messages: []const Inbox.Message, count: usize) []const Inbox.Message {
    var left = count;
    var index = messages.len;
    while (index > 0 and left > 0) {
        index -= 1;
        left -= @intFromBool(messages[index].isStored());
    }
    return messages[index..];
}

/// The file appears once it is complete, and only the user can read it.
fn save(io: std.Io, job: *const Job, messages: []const Inbox.Message) !Counts {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, job.path, .{ .permissions = Inbox.Media.private_file, .replace = true });
    defer file.deinit(io);
    var buffer: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    var writer = file.file.writer(io, &buffer);
    const counts = write(&writer.interface, job.format, job.room, messages) catch return writer.err orelse error.WriteFailed;
    writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    try file.replace(io);
    return counts;
}

/// Writes the messages that the server has, oldest first.
pub fn write(w: *std.Io.Writer, format: Format, room: Room, messages: []const Inbox.Message) std.Io.Writer.Error!Counts {
    var counts: Counts = .{};
    for (messages) |m| if (m.isStored()) {
        counts.messages += 1;
        counts.unreadable += @intFromBool(isUnreadable(m));
    };
    switch (format) {
        .html => try writeHtml(w, room, messages, counts),
        .txt => try writeText(w, room, messages, counts),
        .json => try writeJson(w, room, messages),
    }
    return counts;
}

fn isUnreadable(m: Inbox.Message) bool {
    return m.encrypted and !m.decrypted and !m.redacted;
}

/// A text of the app where a message has none of its own.
fn bodyOf(m: Inbox.Message) Text {
    return if (m.redacted) "Message deleted" else if (isUnreadable(m)) "Unable to decrypt this message" else m.body;
}

fn isEmote(m: Inbox.Message) bool {
    return !m.redacted and std.mem.eql(u8, m.msgtype orelse "", "m.emote");
}

const Stamp = [20]u8;

fn stamp(ms: u64) Stamp {
    // The end of the year 9999, as the sender chooses the number.
    const seconds = @min(ms / 1000, 253_402_300_799);
    var date: [14]u8 = undefined;
    var out: Stamp = undefined;
    _ = std.fmt.bufPrint(&out, "{s}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        Inbox.formatUtcDate(seconds / 86_400, &date)[0..10], seconds / 3600 % 24, seconds / 60 % 60, seconds % 60,
    }) catch unreachable;
    return out;
}

/// Text on one line, so that nobody can write a line in the name of another.
const Line = struct {
    text: Text,

    pub fn format(self: Line, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.text) |ch| try w.writeByte(if (std.ascii.isControl(ch)) ' ' else ch);
    }
};

/// A user, with the ID if the file has metadata or there is no name.
const Who = struct {
    room: Room,
    id: Text,

    pub fn format(self: Who, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const name = Inbox.nameOf(self.room.members, self.id) orelse return w.print("{f}", .{Line{ .text = self.id }});
        try w.print("{f}", .{Line{ .text = name }});
        if (self.room.metadata) try w.print(" ({f})", .{Line{ .text = self.id }});
    }
};

fn writeText(w: *std.Io.Writer, room: Room, messages: []const Inbox.Message, counts: Counts) std.Io.Writer.Error!void {
    try w.print("{f}\n{d} messages", .{ Line{ .text = room.title }, counts.messages });
    if (room.metadata) try w.print(" of {f}, with times in UTC", .{Line{ .text = room.id }});
    try w.writeAll("\n\n");
    for (messages) |m| {
        if (!m.isStored()) continue;
        if (room.metadata) if (m.timestamp_ms) |ms| try w.print("[{s}] ", .{&stamp(ms)});
        if (isEmote(m)) try w.writeAll("* ");
        try w.print("{f}{s} ", .{ Who{ .room = room, .id = m.sender }, if (isEmote(m)) "" else ":" });
        for (bodyOf(m)) |ch| switch (ch) {
            // Nobody can start a line that looks like another message.
            '\n' => try w.writeAll("\n    "),
            '\t' => try w.writeByte('\t'),
            else => if (std.ascii.isControl(ch)) try w.writeByte(' ') else try w.writeByte(ch),
        };
        if (m.edited and !m.redacted) try w.writeAll(" (edited)");
        try w.writeByte('\n');
        if (m.reply_to) |reply| {
            try w.writeAll("    Reply to ");
            if (reply.sender) |sender| try w.print("{f}: ", .{Who{ .room = room, .id = sender }});
            try w.print("{f}\n", .{Line{ .text = reply.body orelse "an earlier message" }});
        }
        if (attachment(m)) |file| {
            try w.print("    Attachment: {f}", .{Line{ .text = file.name }});
            if (file.mimetype) |kind| try w.print(", {f}", .{Line{ .text = kind }});
            if (file.size) |size| try w.print(", {d} bytes", .{size});
            try w.writeByte('\n');
        }
        if (room.metadata) try w.print("    Event {f}\n", .{Line{ .text = m.event_id.? }});
    }
}

/// Never the address or the key of the file, which would open it.
const Attachment = struct { type: Text, name: Text, mimetype: ?Text, size: ?u64 };

fn attachment(m: Inbox.Message) ?Attachment {
    const media = m.media orelse return null;
    return .{
        .type = @tagName(media.msgtype),
        .name = media.filename orelse media.body,
        .mimetype = if (media.info) |info| info.mimetype else null,
        .size = if (media.info) |info| info.size else null,
    };
}

fn writeJson(w: *std.Io.Writer, room: Room, messages: []const Inbox.Message) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false, .whitespace = .indent_1 } };
    const all = room.metadata;
    try json.beginObject();
    try json.objectField("format");
    try json.write("zatrix-chat-export");
    try json.objectField("version");
    try json.write(1);
    try json.objectField("room");
    try json.write(.{ .name = room.title, .id = if (all) @as(?Text, room.id) else null, .encrypted = room.encrypted });
    try json.objectField("messages");
    try json.beginArray();
    for (messages) |m| {
        if (!m.isStored()) continue;
        const time = if (m.timestamp_ms) |ms| stamp(ms) else null;
        const name = Inbox.nameOf(room.members, m.sender);
        try json.write(.{
            .sender = name orelse m.sender,
            .sender_id = if (all) @as(?Text, m.sender) else null,
            .event_id = if (all) m.event_id else null,
            .time = if (all) if (time) |*text| @as(?Text, text) else null else null,
            .timestamp_ms = if (all) m.timestamp_ms else null,
            .type = if (m.redacted) null else m.msgtype,
            .body = bodyOf(m),
            .edited = m.edited and !m.redacted,
            .redacted = m.redacted,
            .undecryptable = isUnreadable(m),
            .reply_to = if (m.reply_to) |reply| @as(?Reply, .{
                .sender = if (reply.sender) |sender| Inbox.nameOf(room.members, sender) orelse sender else null,
                .event_id = if (all) reply.event_id else null,
                .body = reply.body,
            }) else null,
            .thread_root_id = if (all) m.thread_root_id else null,
            .attachment = attachment(m),
        });
    }
    try json.endArray();
    try json.endObject();
    try w.writeByte('\n');
}

const Reply = struct { sender: ?Text, event_id: ?Text, body: ?Text };

/// Escapes for the text and the quoted attributes of HTML.
const Html = struct {
    text: Text,

    pub fn format(self: Html, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.text) |ch| switch (ch) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            '\n', '\t' => try w.writeByte(ch),
            else => try w.writeByte(if (std.ascii.isControl(ch)) ' ' else ch),
        };
    }
};

// The policy keeps even a mistake in the escaping from running or loading anything.
const html_head =
    \\<!doctype html>
    \\<html>
    \\<head>
    \\<meta charset="utf-8">
    \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<style>
    \\:root{color-scheme:light dark}
    \\body{font:15px/1.5 system-ui,sans-serif;max-width:50rem;margin:2rem auto;padding:0 1rem}
    \\article{padding:.5rem 0;border-top:1px solid #8884}
    \\.meta,.note,blockquote{opacity:.7;font-size:.85em}
    \\.body{white-space:pre-wrap;overflow-wrap:anywhere}
    \\blockquote{margin:.2rem 0;padding-left:.6rem;border-left:3px solid #8888}
    \\</style>
    \\
;

fn writeHtmlName(w: *std.Io.Writer, room: Room, id: Text) std.Io.Writer.Error!void {
    try w.print("<strong><bdi>{f}</bdi></strong>", .{Html{ .text = Inbox.nameOf(room.members, id) orelse id }});
}

fn writeHtml(w: *std.Io.Writer, room: Room, messages: []const Inbox.Message, counts: Counts) std.Io.Writer.Error!void {
    try w.writeAll(html_head);
    try w.print("<title>{f}</title>\n</head>\n<body>\n<h1>{f}</h1>\n<p class=\"meta\">{d} messages", .{ Html{ .text = room.title }, Html{ .text = room.title }, counts.messages });
    if (room.metadata) try w.print(" of {f}, with times in UTC", .{Html{ .text = room.id }});
    try w.writeAll("</p>\n");
    for (messages) |m| {
        if (!m.isStored()) continue;
        if (room.metadata) try w.print("<article title=\"{f}\">\n", .{Html{ .text = m.event_id.? }}) else try w.writeAll("<article>\n");
        try w.writeAll("<div>");
        try writeHtmlName(w, room, m.sender);
        if (room.metadata) {
            try w.print(" <span class=\"meta\">{f}", .{Html{ .text = m.sender }});
            if (m.timestamp_ms) |ms| {
                const time = stamp(ms);
                try w.print(" <time datetime=\"{s}\">{s} {s}</time>", .{ &time, time[0..10], time[11..19] });
            }
            try w.writeAll("</span>");
        }
        if (m.edited and !m.redacted) try w.writeAll(" <span class=\"meta\">(edited)</span>");
        try w.writeAll("</div>\n");
        if (m.reply_to) |reply| {
            try w.writeAll("<blockquote>");
            if (reply.sender) |sender| {
                try writeHtmlName(w, room, sender);
                try w.writeAll(" ");
            }
            try w.print("<span dir=\"auto\">{f}</span></blockquote>\n", .{Html{ .text = reply.body orelse "Earlier message" }});
        }
        if (m.redacted or isUnreadable(m)) {
            try w.print("<div class=\"note\">{s}</div>\n", .{bodyOf(m)});
        } else {
            try w.writeAll("<div class=\"body\" dir=\"auto\">");
            if (isEmote(m)) {
                try w.writeAll("* ");
                try writeHtmlName(w, room, m.sender);
                try w.writeAll(" ");
            }
            try w.print("{f}</div>\n", .{Html{ .text = m.body }});
        }
        if (attachment(m)) |file| {
            try w.print("<div class=\"meta\">Attachment: {f}", .{Html{ .text = file.name }});
            if (file.mimetype) |kind| try w.print(", {f}", .{Html{ .text = kind }});
            if (file.size) |size| try w.print(", {d} bytes", .{size});
            try w.writeAll("</div>\n");
        }
        try w.writeAll("</article>\n");
    }
    try w.writeAll("</body>\n</html>\n");
}

fn find(rooms: []const Inbox.Room, id: Text) ?Inbox.Room {
    return for (rooms) |room| {
        if (std.mem.eql(u8, room.id, id)) break room;
    } else null;
}

/// A name for the file that every system takes.
fn fileName(a: std.mem.Allocator, title: Text, format: Format) !Text {
    const name = try a.dupe(u8, design.clipTo(title, 80));
    for (name) |*ch| if (std.mem.findScalar(u8, "/\\:*?\"<>|", ch.*) != null) {
        ch.* = '_';
    };
    const trimmed = std.mem.trim(u8, name, " .");
    return std.fmt.allocPrint(a, "Chat {s}.{t}", .{ if (trimmed.len > 0) trimmed else "export", format });
}

/// Takes the result of the job once it is there.
fn poll(self: *ExportChat, io: std.Io) void {
    if (self.future == null or !self.is_finished.load(.acquire)) return;
    self.result = self.future.?.await(io);
    self.endJob();
}

pub fn view(self: *ExportChat, c: *ui.Context, sys: design.System, env: Env) void {
    self.poll(env.io);
    const tk = sys.tokens;
    // It was left meanwhile.
    const room = find(env.rooms, self.room.?) orelse return self.close(env.io);
    const is_running = self.future != null;
    if (is_running) c.frameIn(0.05);
    const counts: ?Counts = if (self.result) |result| if (result == .done) result.done else null else null;
    var dialog = Dialog.begin(c, sys, .{
        .key = "export-chat",
        .title = sys.t("Export chat"),
        .subtitle = c.print("{s}", .{design.clip(room.title)}),
        .size = .medium,
        .busy = is_running,
        .failure = if (self.no_picker)
            sys.t("The dialog to save files is not available on this system.")
        else if (self.result) |result| if (result == .failed) sys.fmt(c, "Could not export the chat: {s}.", .{sys.tr(result.failed.text())}) else null else null,
    });
    defer {
        dialog.end();
        if (dialog.closed) {
            self.close(env.io);
            c.changed = true;
        }
    }
    if (counts) |done| {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        design.icon(c, .check_circle, 16, tk.success);
        ui.text(c, sys.count(c, done.messages, "Exported 1 message.", "Exported {d} messages."), .{ .size = sys.size(.body), .wrap = true });
        row.end();
        if (done.unreadable > 0) note(c, sys, tk.warning, sys.fmt(c, "{d} of them could not be decrypted, and the file says so.", .{done.unreadable}));
    } else {
        choose(c, sys, sys.t("Format"), &.{ "HTML", sys.t("Plain text"), "JSON" }, Format, &self.format, 0);
        const first = @intFromBool(env.loaded == null);
        if (env.loaded == null and self.scope == .loaded) self.scope = .last_1000;
        choose(c, sys, sys.t("Messages"), &.{ sys.t("Loaded"), sys.t("Last 100"), sys.t("Last 1,000"), sys.t("All stored") }, Scope, &self.scope, first);
        _ = design.toggle(c, sys, sys.t("Include message metadata"), &self.metadata);
        note(c, sys, tk.on_surface_variant, sys.t("Metadata is user IDs, event IDs and times. Only messages stored on this device are exported, without the files attached to them."));
    }
    if (room.encrypted) note(c, sys, tk.warning, sys.t("This room is encrypted, but the exported file is not. Everyone who gets the file can read the messages."));
    dialog.footer(c, sys);
    if (counts != null) {
        if (ui.button(c, sys.t("Done"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
        return;
    }
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    if (ui.button(c, if (is_running) sys.t("Exporting…") else sys.t("Export…"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = is_running }).clicked) {
        c.changed = true;
        const name = fileName(c.alloc(), room.title, self.format) catch return;
        const picked = nanoui.dialog.save(gpa, .{ .title = sys.t("Export chat"), .name = name }) catch {
            self.no_picker = true;
            return;
        };
        const path = picked orelse return;
        defer gpa.free(path);
        self.exportToPath(env, path);
    }
}

fn note(c: *ui.Context, sys: design.System, color: ui.Color, text: Text) void {
    ui.text(c, text, .{ .size = sys.size(.label), .color = color, .wrap = true });
}

/// One of the values of `T` from `first` on.
fn choose(c: *ui.Context, sys: design.System, label: Text, names: []const Text, comptime T: type, value: *T, first: usize) void {
    const group = ui.div(c).column().wFull().gap(6);
    defer group.end();
    ui.text(c, label, .{ .size = sys.size(.label), .weight = .medium, .color = sys.tokens.on_surface_variant });
    ui.key(c, label);
    var index: usize = @backingInt(value.*) - first;
    if (design.segmented(c, sys, names[first..], &index)) value.* = @fromBackingInt(@intCast(index + first));
}

test "a file name keeps nothing that a system could take for a path" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Chat _.._etc_passwd.txt", try fileName(a, "/../etc/passwd", .txt));
    try std.testing.expectEqualStrings("Chat a_b.html", try fileName(a, " a:b.. ", .html));
    try std.testing.expectEqualStrings("Chat export.json", try fileName(a, "..", .json));
    try std.testing.expectEqualStrings("9999-12-31T23:59:59Z", &stamp(std.math.maxInt(u64)));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20Z", &stamp(1_700_000_000_000));
}
