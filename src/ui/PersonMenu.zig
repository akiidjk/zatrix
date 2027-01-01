//! The menu of a person, on their name and picture. It only says what the user chose.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Dropdown = @import("Dropdown.zig");
const PersonMenu = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

menu: Dropdown = .{},
user: ?[]u8 = null,
/// Optional room context when opened from outside the active conversation (e.g. a voice roster).
room: ?[]u8 = null,
/// The composer that a mention goes to.
in_thread: bool = false,

pub const Choice = enum { profile, message, mention, copy_id, toggle_mute, kick, ban };

pub const Voice = struct {
    is_muted: bool,
};

pub const Data = struct {
    name: Text,
    is_me: bool,
    can_mention: bool,
    can_kick: bool,
    can_ban: bool,
    voice: ?Voice = null,
};

pub fn deinit(self: *PersonMenu) void {
    if (self.user) |user| gpa.free(user);
    if (self.room) |room| gpa.free(room);
    self.* = .{};
}

pub fn open(self: *PersonMenu, c: *ui.Context, user: Text, at: ui.Rect) void {
    const copy = gpa.dupe(u8, user) catch return;
    self.deinit();
    self.user = copy;
    self.menu.openAt(c, "person", at);
}

pub fn openInRoom(self: *PersonMenu, c: *ui.Context, user: Text, room_id: Text, at: ui.Rect) void {
    const user_copy = gpa.dupe(u8, user) catch return;
    const room_copy = gpa.dupe(u8, room_id) catch {
        gpa.free(user_copy);
        return;
    };
    self.deinit();
    self.user = user_copy;
    self.room = room_copy;
    self.menu.openAt(c, "person", at);
}

pub fn close(self: *PersonMenu, c: *ui.Context) void {
    if (self.user == null) return;
    self.menu.close(c);
    self.deinit();
}

/// What the user chose. It stays open until `close`, which frees `user`.
pub fn view(self: *PersonMenu, c: *ui.Context, sys: design.System, data: Data) ?Choice {
    const at = self.menu.at orelse return null;
    // What needs a right comes last, as that is known a moment later.
    const voice_muted = if (data.voice) |v| v.is_muted else false;
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        .{ true, .profile, .{ .label = sys.t("Show profile"), .icon = .id } },
        .{ !data.is_me, .message, .{ .label = sys.t("Message"), .icon = .message_plus } },
        .{ data.can_mention, .mention, .{ .label = sys.t("Mention"), .icon = .reply } },
        .{ true, .copy_id, .{ .label = sys.t("Copy ID"), .icon = .copy } },
        .{
            data.voice != null,
            .toggle_mute,
            .{
                .label = if (data.is_me)
                    (if (voice_muted) sys.t("Unmute microphone") else sys.t("Mute microphone"))
                else
                    (if (voice_muted) sys.t("Unmute for me") else sys.t("Mute for me")),
                .icon = if (voice_muted) (if (data.is_me) .microphone else .speaker) else .microphone_off,
                .apart = true,
            },
        },
        .{ data.can_kick, .kick, .{ .label = sys.t("Remove from room…"), .icon = .log_out, .apart = true, .danger = true } },
        .{ data.can_ban, .ban, .{ .label = sys.t("Ban…"), .icon = .close, .apart = !data.can_kick, .danger = true } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    const it = design.menu(c, sys, "person-menu", at, data.name, null, entries[0..n]);
    if (it.beside) self.close(c);
    return if (it.chosen) |index| choices[index] else null;
}
