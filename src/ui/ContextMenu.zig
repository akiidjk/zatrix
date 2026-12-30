//! What opens the menu of a thing besides its button: a right-click on it, or Shift+F10 while something
//! in it has the keyboard.
const ui = @import("nanoui").ui;
const LongList = @import("LongList.zig");

/// Where the menu of `box` goes if it was asked for: the pointer, or what has the keyboard. Call it
/// after what is in the box, which comes first and takes the request.
pub fn asked(c: *ui.Context, box: ui.Div) ?ui.Rect {
    // What has a menu is no button for that alone.
    const hand = c.hand_cursor;
    c.hand_cursor = false;
    defer c.hand_cursor = hand;
    if (box.secondaryClicked()) {
        // `TextMenu` has that of a text field.
        if (fieldOf(c, c.hot) != null) return null;
        c.input.secondary = false;
        return .{ .x = c.input.mouse.x, .y = c.input.mouse.y };
    }
    if (!isKey(c) or !LongList.hasFocus(c, box.index) or fieldOf(c, c.focus) != null) return null;
    return takeKey(c);
}

fn isKey(c: *const ui.Context) bool {
    const input = &c.input;
    return input.key == .f10 and input.shift and !input.ctrl and !input.alt and !input.cmd;
}

fn takeKey(c: *ui.Context) ?ui.Rect {
    const rect = c.rects.get(c.focus) orelse return null;
    c.input.key = null;
    c.changed = true;
    return rect;
}

/// The text field with this ID, once it was drawn.
pub fn fieldOf(c: *const ui.Context, id: u64) ?ui.access.Item {
    if (id == 0) return null;
    return for (c.a11y_items.items) |item| {
        if (item.id == id and item.role == .text_field) break item;
    } else null;
}

/// The same for the text field at the pointer or with the keyboard.
pub fn askedField(c: *ui.Context) ?struct { id: u64, at: ui.Rect } {
    if (c.input.secondary) {
        const found = fieldOf(c, c.hot) orelse return null;
        c.input.secondary = false;
        c.changed = true;
        return .{ .id = found.id, .at = .{ .x = c.input.mouse.x, .y = c.input.mouse.y } };
    }
    if (!isKey(c)) return null;
    const found = fieldOf(c, c.focus) orelse return null;
    return .{ .id = found.id, .at = takeKey(c) orelse return null };
}
