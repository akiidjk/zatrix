//! How key combinations are written on each system. `ui.Shortcut` already takes `cmd` for Control
//! where there is no Command key.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const i18n = @import("i18n.zig");
const Text = []const u8;
pub const Os = std.Target.Os.Tag;

/// The tests look for the same labels on every system.
pub const native: Os = if (builtin.is_test) .linux else builtin.os.tag;

pub fn modKey(os: Os) Text {
    return if (os.isDarwin()) "Cmd" else "Ctrl";
}

/// Goes to the suggestions for a word, with the main modifier. Cmd+. cancels on macOS, and Cmd+; is
/// about spelling there.
pub fn spellingKey(os: Os) u21 {
    return if (os.isDarwin()) ';' else '.';
}

/// The combination of the main modifier with `keys`, as in `label(os, "Shift+P")`.
pub fn label(os: Os, comptime keys: Text) Text {
    return if (os.isDarwin()) "Cmd+" ++ keys else "Ctrl+" ++ keys;
}

/// What a combination with the main modifier does from everywhere, beside the ones that `Workspace`
/// knows for itself. Ctrl+Shift with D, I or U belongs to GTK or the input method on Linux, and with A, D
/// or S desktops like Hyprland use it for media.
pub const Action = enum {
    room_list,
    side_panel,
    members,
    threads,
    pinned,
    emoji,
    upload,
    mark_read,
    mute,
    new_message,
    notifications,
    help,

    pub fn label(self: Action) Text {
        return switch (self) {
            .room_list => i18n.mark("Show or hide the room list"),
            .side_panel => i18n.mark("Show or hide the side panel"),
            .members => i18n.mark("Members of the room"),
            .threads => i18n.mark("Threads of the room"),
            .pinned => i18n.mark("Pinned messages"),
            .emoji => i18n.mark("Insert emoji"),
            .upload => i18n.mark("Attach a photo or video"),
            .mark_read => i18n.mark("Mark the room as read"),
            .mute => i18n.mark("Microphone on or off in a call"),
            .new_message => i18n.mark("New message"),
            .notifications => i18n.mark("Notifications"),
            .help => i18n.mark("Keyboard shortcuts"),
        };
    }

    fn combination(self: Action) Text {
        return switch (self) {
            .room_list => "Shift+L",
            .side_panel => "Shift+B",
            .members => "U",
            .threads => "Shift+T",
            .pinned => "P",
            .emoji => "E",
            .upload => "O",
            .mark_read => "Shift+R",
            .mute => "Shift+M",
            .new_message => "N",
            .notifications => "Shift+N",
            .help => "/",
        };
    }

    pub fn keys(self: Action, os: Os) Text {
        return switch (self) {
            inline else => |action| label_of(os, comptime action.combination()),
        };
    }

    /// Whether it was pressed, which nothing else sees then.
    pub fn isPressed(self: Action, c: *ui.Context) bool {
        const text = self.combination();
        const key = std.ascii.toLower(text[text.len - 1]);
        const is_shifted = text.len > 1;
        if (c.shortcut(.{ .key = key, .cmd = true, .shift = is_shifted })) return true;
        // Many keyboards have the slash on another key, with Shift.
        return key == '/' and c.shortcut(.{ .key = key, .cmd = true, .shift = true });
    }
};
const label_of = label;
