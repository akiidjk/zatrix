//! How key combinations are written on each system. `ui.Shortcut` already takes `cmd` for Control
//! where there is no Command key.
const std = @import("std");
const builtin = @import("builtin");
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
