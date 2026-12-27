//! The right-to-left layout. NanoUI lays out from the left only, so this turns the finished tree of a
//! frame around before it is laid out: rows begin at the right, and so do texts. The order in which
//! boxes were built stays, and with it the one of Tab and of screen readers.
const std = @import("std");
const ui = @import("nanoui").ui;

const none = std.math.maxInt(u32);

/// `root` and all in it. Call it once, after the last box ended.
pub fn mirror(c: *ui.Context, root: u32) void {
    // What maps the pointer to a value from its left edge has to be drawn like that too.
    var fixed: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (c.a11y_items.items) |item| if (item.role == .slider) fixed.put(c.alloc(), item.node_index, {}) catch return;
    visit(c, &fixed, root);
}

fn visit(c: *ui.Context, fixed: *const std.AutoHashMapUnmanaged(u32, void), index: u32) void {
    const node = c.node(index);
    // A field measures its text and its caret from the left. Code reads that way in every language, and
    // so do the controls over a video or a picture.
    if (node.text_input or fixed.contains(index) or node.style.scroll_x or node.style.layer >= 20) return;
    const style = &node.style;
    std.mem.swap(f32, &style.padding.left, &style.padding.right);
    if (style.direction == .row) {
        style.justify = switch (style.justify) {
            .start => .end,
            .end => .start,
            else => style.justify,
        };
        // ponytail: a row that wraps over several lines keeps its order, as turning it would put its
        // first line last. It needs the lines, which only NanoUI's layout knows.
        if (style.wrap_rows == null or isOneLine(c, index)) reverse(c, index);
    } else style.align_items = switch (style.align_items) {
        .start => .end,
        .end => .start,
        else => style.align_items,
    };
    if (node.content == .text and !node.content.text.style.mono) {
        const text = &node.content.text.style;
        text.text_align = switch (text.text_align) {
            .start => .end,
            .end => .start,
            .center => .center,
        };
    }
    var child = node.first_child;
    while (child != none) : (child = c.node(child).next) visit(c, fixed, child);
}

/// By where the children were in the last frame. Their order changes no line.
fn isOneLine(c: *ui.Context, index: u32) bool {
    var top: f32 = -std.math.inf(f32);
    var bottom = std.math.inf(f32);
    var child = c.node(index).first_child;
    while (child != none) : (child = c.node(child).next) {
        const node = c.node(child);
        if (node.style.absolute) continue;
        const rect = c.rects.get(node.id) orelse return false;
        top = @max(top, rect.y);
        bottom = @min(bottom, rect.y + rect.h);
    }
    return top <= bottom;
}

/// The children of a row, except those out of its flow, which stay on top.
fn reverse(c: *ui.Context, index: u32) void {
    var turned: u32 = none;
    var last: u32 = none;
    var above_first: u32 = none;
    var above_last: u32 = none;
    var child = c.node(index).first_child;
    while (child != none) {
        const node = c.node(child);
        const next = node.next;
        node.next = none;
        if (node.style.absolute) {
            if (above_last == none) above_first = child else c.node(above_last).next = child;
            above_last = child;
        } else {
            node.next = turned;
            if (turned == none) last = child;
            turned = child;
        }
        child = next;
    }
    if (turned == none) turned = above_first else c.node(last).next = above_first;
    c.node(index).first_child = turned;
    c.node(index).last_child = if (above_last != none) above_last else last;
}
