//! The rows of a long list that a frame builds: those near the view, and those that Tab, a menu or a
//! drag can need. Empty boxes as high as the others stand for them, so that everything keeps its place.
//!
//! `ui.virtualList` does this for the timeline. It guesses the height of a row that it never built, and
//! it makes the box that scrolls. Rows with known heights keep the scrollbar and every offset exact, and
//! they can be in boxes of their own.
const std = @import("std");
const ui = @import("nanoui").ui;
const LongList = @This();

/// Every row's height, from first to last.
heights: []const f32,
/// What the box around the rows leaves between them.
gap: f32,
/// The view, from the top of the first row.
from: f32,
to: f32,
/// Rows to build wherever they are, with the ones beside them, which Tab reaches from there. They count
/// from another row if this list goes on after others, which had `first` rows.
keep: []const usize = &.{},
first: usize = 0,
at: usize = 0,
top: f64 = 0,

/// Built beyond the view on each side. A height above the list can be one frame old.
const margin = 300;

/// The index of the next row to build, in the box that is open. Null after the last one.
pub fn next(self: *LongList, c: *ui.Context) ?usize {
    const start = self.top;
    while (self.at < self.heights.len and !self.isBuilt(self.at)) self.pass();
    if (self.top > start) {
        ui.div(c).wFull().h(@floatCast(self.top - start - self.gap)).end();
        // A scroll cannot move the last picture, as rows are missing in it.
        c.retain.virtual_list = true;
    }
    if (self.at == self.heights.len) return null;
    defer self.pass();
    return self.at;
}

fn pass(self: *LongList) void {
    self.top += self.heights[self.at] + self.gap;
    self.at += 1;
}

fn isBuilt(self: *const LongList, index: usize) bool {
    // Tab comes in at both ends.
    if (index == 0 or index + 1 == self.heights.len) return true;
    if (self.top + self.heights[index] >= self.from - margin and self.top <= self.to + margin) return true;
    const place = self.first + index;
    return for (self.keep) |kept| {
        if (place + 1 >= kept and place <= kept + 1) break true;
    } else false;
}

/// How high the rows are together, each with a gap before it.
pub fn heightOf(heights: []const f32, gap: f32) f32 {
    var sum: f64 = 0;
    for (heights) |height| sum += height + gap;
    return @floatCast(sum);
}

/// Whether the box or something in it has the keyboard. For a box that is finished.
pub fn hasFocus(c: *ui.Context, box: u32) bool {
    if (c.focus == 0) return false;
    return for (c.nodes.items[box..]) |node| {
        if (node.id == c.focus) break true;
    } else false;
}
