//! Commands that the composer takes instead of a message, such as `/me`: what a text asks for, the
//! suggestions while one is typed, and the list of them all. The workspace carries them out.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const ui = @import("nanoui").ui;
const Inbox = @import("../Inbox.zig");
const Markdown = @import("../client/Markdown.zig");
const design = @import("../design.zig");
const Echoes = @import("Echoes.zig");
const SlashCommands = @This();
const Text = []const u8;

const max_shown = 8;
const row_h = 32;

pub const Command = enum {
    me,
    shrug,
    tableflip,
    unflip,
    plain,
    spoiler,
    location,
    nick,
    topic,
    join,
    part,
    leave,
    invite,
    kick,
    ban,
    unban,
    help,

    pub fn usage(self: Command) Text {
        return switch (self) {
            .me => "/me <text>",
            .shrug => "/shrug [text]",
            .tableflip => "/tableflip [text]",
            .unflip => "/unflip [text]",
            .plain => "/plain <text>",
            .spoiler => "/spoiler [reason |] <text>",
            .location => "/location [latitude, longitude] [description]",
            .nick => "/nick <new display name>",
            .topic => "/topic <new topic>",
            .join => "/join <#room:server or !id:server>",
            .part => "/part",
            .leave => "/leave",
            .invite => "/invite <@user:server>",
            .kick => "/kick <@user:server> [reason]",
            .ban => "/ban <@user:server> [reason]",
            .unban => "/unban <@user:server>",
            .help => "/help",
        };
    }

    pub fn about(self: Command) Text {
        return switch (self) {
            .me => i18n.mark("Say what you do"),
            .shrug => i18n.mark("Add ¯\\_(ツ)_/¯"),
            .tableflip => i18n.mark("Add (╯°□°)╯︵ ┻━┻"),
            .unflip => i18n.mark("Add ┬─┬ノ( º _ ºノ)"),
            .plain => i18n.mark("Send without formatting"),
            .spoiler => i18n.mark("Mark a text as a spoiler"),
            .location => i18n.mark("Share a place or your position"),
            .nick => i18n.mark("Change your display name everywhere"),
            .topic => i18n.mark("Change the topic of this room"),
            .join => i18n.mark("Join a room"),
            .part, .leave => i18n.mark("Leave this room"),
            .invite => i18n.mark("Invite someone to this room"),
            .kick => i18n.mark("Remove someone from this room"),
            .ban => i18n.mark("Ban someone from this room"),
            .unban => i18n.mark("Let someone come back"),
            .help => i18n.mark("Show all commands"),
        };
    }
};

const shrug = "¯\\_(ツ)_/¯";
const tableflip = "(╯°□°)╯︵ ┻━┻";
const unflip = "┬─┬ノ( º _ ºノ)";

pub const Parsed = union(enum) {
    message: Echoes.Outgoing,
    request: Inbox.Action.Request,
    /// Leave the room of the composer.
    leave,
    help,
    /// Share a place. Has what follows the command.
    location: Text,
    /// Something is missing or wrong after the command.
    usage: Command,
    /// The name that no command has.
    unknown: Text,
    too_long,
};

/// The name of the command that a text starts with, or null if it is an ordinary message.
fn nameIn(text: Text) ?Text {
    if (text.len < 2 or text[0] != '/' or text[1] == '/') return null;
    const name = text[1 .. std.mem.findAny(u8, text, " \t\r\n") orelse text.len];
    return if (name.len > 0) name else null;
}

fn named(name: Text) ?Command {
    return for (std.enums.values(Command)) |command| {
        if (std.ascii.eqlIgnoreCase(@tagName(command), name)) break command;
    } else null;
}

/// Whether the text is one of the commands here.
pub fn isCommand(text: Text) bool {
    return named(nameIn(text) orelse return false) != null;
}

/// What the text of a composer in `room` asks for. The result borrows from `text` and `a`, an arena.
pub fn parse(a: std.mem.Allocator, room: Text, text: Text) error{OutOfMemory}!Parsed {
    const name = nameIn(text) orelse return .{ .message = if (std.mem.startsWith(u8, text, "//"))
        .{ .body = text[1..], .typed = text }
    else
        .{ .body = text } };
    const command = named(name) orelse return .{ .unknown = name };
    const rest = std.mem.trim(u8, text[1 + name.len ..], " \t\r\n");
    switch (command) {
        .shrug, .tableflip, .unflip => {
            const face = switch (command) {
                .shrug => shrug,
                .tableflip => tableflip,
                else => unflip,
            };
            const body = if (rest.len == 0) face else try std.mem.concat(a, u8, &.{ rest, " ", face });
            // Its backslash and underscores are no Markdown.
            return literal(a, text, body);
        },
        .part, .leave => return if (rest.len > 0) .{ .usage = command } else .leave,
        .help => return .help,
        .location => return .{ .location = rest },
        else => if (rest.len == 0) return .{ .usage = command },
    }
    // The first word of the rest, and what follows it.
    const split = std.mem.findAny(u8, rest, " \t\r\n") orelse rest.len;
    const word = rest[0..split];
    const reason = std.mem.trim(u8, rest[split..], " \t\r\n");
    switch (command) {
        .me => return .{ .message = .{ .body = rest, .style = .{ .msgtype = .emote }, .typed = text } },
        .plain => return literal(a, text, rest),
        .spoiler => {
            const bar = std.mem.find(u8, rest, " | ");
            const why = std.mem.trim(u8, rest[0 .. bar orelse 0], " \t\r\n");
            const hidden = std.mem.trim(u8, if (bar) |at| rest[at + 3 ..] else rest, " \t\r\n");
            const html = try Markdown.spoilerHtml(a, why, hidden) orelse return .too_long;
            const label = if (why.len > 0) try std.mem.concat(a, u8, &.{ "[Spoiler: ", why, "] " }) else "[Spoiler] ";
            return .{ .message = .{ .body = try std.mem.concat(a, u8, &.{ label, hidden }), .style = .{ .html = html }, .typed = text } };
        },
        .nick => return .{ .request = .{ .set_display_name = rest } },
        .topic => return .{ .request = .{ .set_room_topic = .{ .room_id = room, .topic = rest } } },
        .join => {
            const valid = if (matrix.RoomAlias.parse(word)) |_| true else |_| if (matrix.RoomId.parse(word)) |_| true else |_| false;
            return if (valid and reason.len == 0) .{ .request = .{ .join_room = .{ .room = word } } } else .{ .usage = command };
        },
        .invite, .unban, .kick, .ban => {
            _ = matrix.UserId.parseHistorical(word) catch return .{ .usage = command };
            if (command == .invite or command == .unban) {
                if (reason.len > 0) return .{ .usage = command };
                return .{ .request = if (command == .invite)
                    .{ .invite_user = .{ .room_id = room, .user_id = word } }
                else
                    .{ .unban_user = .{ .room_id = room, .user_id = word } } };
            }
            const target: matrix.rooms.ModerationRequest = .{ .room_id = room, .user_id = word, .reason = if (reason.len > 0) reason else null };
            return .{ .request = if (command == .kick) .{ .kick_user = target } else .{ .ban_user = target } };
        },
        .shrug, .tableflip, .unflip, .part, .leave, .help, .location => unreachable,
    }
}

fn literal(a: std.mem.Allocator, typed: Text, body: Text) !Parsed {
    const html = try Markdown.literalHtml(a, body) orelse return .too_long;
    return .{ .message = .{ .body = body, .style = .{ .html = html }, .typed = typed } };
}

/// What to say once a request from here is done, and what it did not do if it failed.
pub fn outcome(request: Inbox.Action.Request) struct { done: Text, failed: Text } {
    return switch (request) {
        .set_display_name => .{ .done = i18n.mark("Your display name was changed"), .failed = i18n.mark("change your display name") },
        .set_room_topic => .{ .done = i18n.mark("The topic was changed"), .failed = i18n.mark("change the topic") },
        .invite_user => .{ .done = i18n.mark("Invitation sent"), .failed = i18n.mark("send the invitation") },
        .kick_user => .{ .done = i18n.mark("Removed from the room"), .failed = i18n.mark("remove them from the room") },
        .ban_user => .{ .done = i18n.mark("Banned from the room"), .failed = i18n.mark("ban them from the room") },
        .unban_user => .{ .done = i18n.mark("The ban was lifted"), .failed = i18n.mark("lift the ban") },
        .stop_live_location => .{ .done = i18n.mark("You no longer share your live location"), .failed = i18n.mark("stop sharing your live location") },
        else => .{ .done = i18n.mark("Done"), .failed = i18n.mark("do that") },
    };
}

index: usize = 0,
/// The name that `index` belongs to, by its hash.
typed: u64 = 0,
/// The name whose suggestions Escape closed.
dismissed: u64 = 0,
/// Suggestions are shown. Reset in every frame.
open: bool = false,
/// The list of all commands is shown over the composer.
help: bool = false,

pub fn escape(self: *SlashCommands) bool {
    if (self.open) {
        self.open = false;
        self.dismissed = self.typed;
    } else if (self.help) {
        self.help = false;
    } else return false;
    return true;
}

/// Shows the suggestions above the field, and takes the keys that choose one from it. Call right
/// before drawing the field.
pub fn view(self: *SlashCommands, c: *ui.Context, sys: design.System, field: *ui.TextBuffer) void {
    if (field.last_id == 0 or c.focus != field.last_id) return;
    const edit = c.edits.get(field.last_id) orelse return;
    const text = field.text();
    const caret = field.want_caret orelse edit.caret;
    const end = std.mem.findAny(u8, text, " \t\r\n") orelse text.len;
    if (edit.marked != null or !std.mem.startsWith(u8, text, "/") or std.mem.startsWith(u8, text, "//") or caret == 0 or caret > end) {
        self.dismissed = 0;
        return;
    }
    const name = text[1..end];
    const hash = std.hash.Wyhash.hash(1, name);
    if (hash != self.typed) self.index = 0;
    self.typed = hash;
    if (hash == self.dismissed) return;

    var found: [std.enums.values(Command).len]Command = undefined;
    var count: usize = 0;
    for (std.enums.values(Command)) |command| if (std.ascii.startsWithIgnoreCase(@tagName(command), name)) {
        found[count] = command;
        count += 1;
    };
    if (count == 0) return;
    self.open = true;
    self.index = @min(self.index, count - 1);
    var chosen: ?Command = null;
    // Enter sends a command that is typed out.
    const is_whole = std.ascii.eqlIgnoreCase(@tagName(found[self.index]), name);
    if (design.takeListKey(c, !is_whole)) |key| switch (key) {
        .up => self.index = if (self.index == 0) count - 1 else self.index - 1,
        .down => self.index = (self.index + 1) % count,
        .choose => chosen = found[self.index],
    };

    if (c.rects.get(field.last_id)) |box| {
        const first = (self.index + 1) -| max_shown;
        const shown = found[first..@min(count, first + max_shown)];
        const h: f32 = @as(f32, @floatFromInt(shown.len)) * row_h + 10;
        ui.key(c, "slash-commands");
        const list = ui.div(c).fixed().offset(box.x, @max(0, box.y - h - 8)).w(@min(520, box.w)).h(h).layer(6).column().p(4)
            .rounded(design.radii.md).bg(sys.tokens.surface_low).border(sys.tokens.outline_variant).borderW(1).occlude();
        defer list.end();
        for (shown, first..) |command, i| {
            ui.key(c, @tagName(command));
            const row = ui.div(c).row().wFull().h(row_h).px(8).gap(10).itemsCenter().rounded(sys.radius)
                .bg(if (i == self.index) sys.tokens.primary_container else sys.tokens.surface_low).hover(sys.tokens.primary_container).control();
            describe(c, sys, command);
            row.end();
            ui.access.describe(c, row.index, .{ .role = .button, .label = command.usage(), .selected = i == self.index });
            // The press, as it also takes the focus from the field.
            if (row.hovered() and c.input.pressed and c.input.button == .left) chosen = command;
        }
    }
    if (chosen) |command| {
        const inserted = c.print("/{t}{s}", .{ command, if (end == text.len) " " else "" });
        if (field.replace(0, end, inserted) == inserted.len) field.want_caret = inserted.len;
        field.focus();
        self.open = false;
        c.changed = true;
    }
}

/// All commands, inside the composer.
pub fn viewHelp(self: *SlashCommands, c: *ui.Context, sys: design.System) void {
    if (!self.help) return;
    ui.key(c, "slash-help");
    const box = ui.div(c).column().wFull().rounded(sys.radius).bg(sys.tokens.surface).border(sys.tokens.outline_variant).borderW(1);
    defer box.end();
    {
        const head = ui.div(c).row().wFull().px(10).py(4).itemsCenter();
        defer head.end();
        ui.text(c, sys.t("Commands"), .{ .size = sys.size(.label), .weight = .semibold });
        ui.spacer(c);
        if (design.iconButton(c, "slash-help-close", .close, false, sys, sys.t("Close the list of commands (Escape)"))) self.help = false;
    }
    design.hLine(c, sys.tokens.outline_variant);
    const list = ui.div(c).column().wFull().maxH(@min(260, c.size.h / 3)).scrollY().px(10).py(6).gap(6);
    defer list.end();
    for (std.enums.values(Command)) |command| {
        const row = ui.div(c).row().wFull().gap(10).itemsCenter();
        describe(c, sys, command);
        row.end();
    }
    ui.text(c, sys.t("Start with // to send a text that begins with a slash."), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .wrap = true });
}

fn describe(c: *ui.Context, sys: design.System, command: Command) void {
    ui.text(c, command.usage(), .{ .size = sys.size(.body), .weight = .medium });
    ui.spacer(c);
    ui.text(c, sys.tr(command.about()), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
}
