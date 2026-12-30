//! Marks the wrong words of a composer, and offers what to do about the one at the caret.
//!
//! NanoUI draws the marks and tells screen readers of them. It asks `mark` in every frame of a field
//! that has the keyboard, so the answer is kept until the text changes.
const std = @import("std");
const ui = @import("nanoui").ui;
const i18n = @import("../i18n.zig");
const design = @import("../design.zig");
const shortcuts = @import("../shortcuts.zig");
const spellcheck = @import("../spellcheck.zig");
const ByteRange = spellcheck.ByteRange;
const Text = []const u8;
const Spellcheck = @This();
const gpa = std.heap.c_allocator;

const max_guesses = 5;
/// ponytail: NanoUI draws no more marks than this, so later words wait until earlier ones are right.
const max_marks = ui.text_spell.max_matches;
const max_verdicts = 4096;

pub const Status = enum { opening, available, unavailable };

/// Where dictionaries come from. Null in tests and previews, which must not open those of the system.
opener: ?spellcheck.Opener = null,
/// The tag of the system locale.
system_tag: [i18n.max_tag]u8 = undefined,
system_tag_len: usize = 0,

/// Set by `update`, for this frame.
io: std.Io = undefined,
enabled: bool = false,
language: spellcheck.Language = .{},

state: enum { closed, opening, open } = .closed,
checker: spellcheck.SpellChecker = .unavailable,
job: ?std.Io.Future(spellcheck.SpellChecker) = null,
is_done: std.atomic.Value(bool) = .init(false),

/// Whether a word is right, by its hash. No word is kept.
verdicts: std.AutoHashMapUnmanaged(u64, bool) = .empty,
/// Of the last field and its text.
field: u64 = 0,
hash: u64 = 0,
marks: [max_marks]ByteRange = undefined,
count: usize = 0,
/// The dictionary knows other words now.
is_stale: bool = true,
/// Where the word starts that is being written. It is not wrong before it is done.
typing: ?usize = null,
/// How often a text was looked through.
scans: usize = 0,
c: *ui.Context = undefined,

/// The wrong word at the caret.
target: ?ByteRange = null,
/// The start of the one that Escape closed, until the caret leaves it.
dismissed: ?usize = null,
/// Suggestions are shown. Reset in every frame.
is_shown: bool = false,
is_hovered: bool = false,
/// The word could not be added.
has_failed: bool = false,
/// The buttons of the last frame.
buttons: [max_guesses + 2]u64 = undefined,
button_count: usize = 0,
arena: std.heap.ArenaAllocator = .init(gpa),
guesses: []const Text = &.{},
/// The word they are for, by its hash.
guessed: ?u64 = null,

pub fn setSystemTag(self: *Spellcheck, tag: Text) void {
    self.system_tag_len = @min(tag.len, self.system_tag.len);
    @memcpy(self.system_tag[0..self.system_tag_len], tag[0..self.system_tag_len]);
}

/// Forgets all words, also the ignored ones, and keeps only where dictionaries come from.
pub fn close(self: *Spellcheck, io: std.Io) void {
    if (self.job) |*job| self.checker = job.await(io);
    self.checker.deinit();
    self.verdicts.deinit(gpa);
    self.arena.deinit();
    self.* = .{ .opener = self.opener, .system_tag = self.system_tag, .system_tag_len = self.system_tag_len };
}

/// Call once in every frame, before the fields.
pub fn update(self: *Spellcheck, c: *ui.Context, io: std.Io, enabled: bool, choice: i18n.Choice) void {
    const language: spellcheck.Language = .choose(choice, self.system_tag[0..self.system_tag_len]);
    if (self.state != .closed and (!enabled or !std.meta.eql(language, self.language))) self.close(io);
    self.io = io;
    self.enabled = enabled;
    self.language = language;
    self.is_shown = false;
    if (c.focus != self.field) self.dismissed = null;
    if (self.job) |*job| {
        if (self.is_done.load(.acquire)) {
            self.checker = job.await(io);
            self.job = null;
            self.state = .open;
            c.changed = true;
        } else c.frameIn(0.05);
    }
}

pub fn status(self: *const Spellcheck) Status {
    return if (self.state != .open) .opening else if (self.checker.isAvailable()) .available else .unavailable;
}

/// Opens the dictionary, the first time that it is of use.
pub fn prepare(self: *Spellcheck, c: *ui.Context) void {
    if (!self.enabled or self.state != .closed) return;
    const opener = self.opener orelse {
        self.state = .open;
        return;
    };
    if (opener.is_slow) {
        self.is_done.store(false, .monotonic);
        if (self.io.concurrent(run, .{ opener, self.language, &self.is_done })) |job| {
            self.job = job;
            self.state = .opening;
            c.frameIn(0.05);
            return;
        } else |_| {}
    }
    self.checker = opener.open(opener.ctx, self.language);
    self.state = .open;
}

fn run(opener: spellcheck.Opener, language: spellcheck.Language, is_done: *std.atomic.Value(bool)) spellcheck.SpellChecker {
    defer is_done.store(true, .release);
    return opener.open(opener.ctx, language);
}

/// Call right before drawing the field, and `detach` after it. Whether the field is to have marks.
pub fn attach(self: *Spellcheck, c: *ui.Context, field: *const ui.TextBuffer) bool {
    if (field.last_id == 0 or c.focus != field.last_id) return false;
    self.prepare(c);
    if (!self.checker.isAvailable()) return false;
    self.c = c;
    if (field.text().len == 0) {
        // NanoUI does not ask about it, and what follows is written now.
        self.field = field.last_id;
        self.hash = hashOf("");
        self.count = 0;
        self.is_stale = false;
        self.target = null;
        self.dismissed = null;
    }
    c.spell_check = .{ .ctx = self, .check = mark };
    return true;
}

pub fn detach(c: *ui.Context) void {
    c.spell_check = .{};
}

fn mark(ctx: ?*anyopaque, text: Text, out: []ByteRange) usize {
    const self: *Spellcheck = @ptrCast(@alignCast(ctx.?));
    const c = self.c;
    const edit = c.edits.getPtr(c.focus) orelse return 0;
    const low = @min(edit.caret, edit.anchor);
    const high = @max(edit.caret, edit.anchor);
    const hash = hashOf(text);
    if (self.is_stale or self.field != c.focus or self.hash != hash) {
        const is_written = !self.is_stale and self.field == c.focus;
        self.scan(text);
        self.field = c.focus;
        self.hash = hash;
        self.is_stale = false;
        self.has_failed = false;
        self.typing = if (is_written and low == high) for (self.marks[0..self.count]) |range| {
            if (range.end == low) break range.start;
        } else null else null;
    }
    var count: usize = 0;
    var target: ?ByteRange = null;
    var is_writing = false;
    for (self.marks[0..self.count]) |range| {
        if (self.typing == range.start and low == high and range.end == low) {
            is_writing = true;
            continue;
        }
        // An input method is not done with it.
        if (edit.marked) |marked| if (marked[0] <= range.end and marked[1] >= range.start) continue;
        if (count < out.len) {
            out[count] = range;
            count += 1;
        }
        const is_at_caret = if (low == high) range.start <= low and low <= range.end else range.start == low and range.end == high;
        if (is_at_caret) target = range;
    }
    if (!is_writing) self.typing = null;
    if (target == null or target.?.start != self.dismissed) self.dismissed = null else target = null;
    if (!std.meta.eql(target, self.target)) {
        self.target = target;
        self.has_failed = false;
        // The suggestions are drawn before the field.
        c.frameIn(0);
    }
    return count;
}

fn scan(self: *Spellcheck, text: Text) void {
    self.scans += 1;
    self.count = 0;
    var words: spellcheck.Words = .{ .text = text };
    while (self.count < self.marks.len) {
        const range = words.next() orelse break;
        if (self.isRight(text[range.start..range.end])) continue;
        self.marks[self.count] = range;
        self.count += 1;
    }
}

fn isRight(self: *Spellcheck, word: Text) bool {
    const key = hashOf(word);
    if (self.verdicts.get(key)) |known| return known;
    const is_right = self.checker.checkWord(word);
    if (self.verdicts.count() >= max_verdicts) self.verdicts.clearRetainingCapacity();
    // Without memory it is looked up again.
    self.verdicts.put(gpa, key, is_right) catch {};
    return is_right;
}

fn hashOf(text: Text) u64 {
    return std.hash.Wyhash.hash(0, text);
}

/// Closes the suggestions, or goes back from them to the field.
pub fn escape(self: *Spellcheck, c: *ui.Context) bool {
    const target = self.target orelse return false;
    if (!self.is_shown) return false;
    if (c.focus == self.field) {
        self.dismissed = target.start;
        self.target = null;
    } else c.focus = self.field;
    c.changed = true;
    return true;
}

/// Shows the suggestions for the word at the caret. Call it where they go, before the field.
pub fn view(self: *Spellcheck, c: *ui.Context, sys: design.System, field: *ui.TextBuffer) void {
    if (!self.checker.isAvailable() or field.last_id == 0 or field.last_id != self.field) return;
    if (self.target == null and self.dismissed == null) return;
    const text = field.text();
    // Changed since. The field says what holds now.
    if (hashOf(text) != self.hash) return;
    const is_asked = c.focus == self.field and takeShortcut(c, sys.os);
    if (is_asked and self.target == null) {
        self.target = for (self.marks[0..self.count]) |marked| {
            if (marked.start == self.dismissed) break marked;
        } else null;
        self.dismissed = null;
    }
    const range = self.target orelse return;
    if (range.start > range.end or range.end > text.len) return;
    const has_focus = std.mem.findScalar(u64, self.buttons[0..self.button_count], c.focus) != null;
    // A press takes the keyboard from the field before the click is done.
    if (c.focus != self.field and !has_focus and !self.is_hovered) {
        self.target = null;
        return;
    }
    const word = text[range.start..range.end];
    self.guess(word);
    self.is_shown = true;

    ui.key(c, "spelling");
    const bar = ui.div(c).row().wFull().itemsCenter().gap(6).wrapRows(6);
    defer bar.end();
    self.is_hovered = bar.hovered();
    self.button_count = 0;
    ui.text(c, sys.t("Spelling:"), .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant });
    var chosen: ?Text = null;
    for (self.guesses[0..@min(self.guesses.len, max_guesses)]) |guessed| {
        // A dictionary has no long words, but it is not ours.
        const shown = design.clipTo(guessed, 40);
        if (self.button(c, sys, shown, sys.fmt(c, "Replace with {s}", .{shown}), .secondary)) chosen = guessed;
    }
    if (self.guesses.len == 0) ui.text(c, sys.t("No suggestions"), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant });
    const is_added = self.button(c, sys, sys.t("Add to dictionary"), sys.t("Add to dictionary"), .ghost);
    const is_ignored = self.button(c, sys, sys.t("Ignore"), sys.t("Ignore"), .ghost);
    if (self.has_failed) ui.text(c, sys.t("Could not add the word to the dictionary."), .{ .size = sys.size(.caption), .color = sys.tokens.warning, .wrap = true });
    if (is_asked) {
        c.focus = self.buttons[0];
        c.changed = true;
    }

    if (chosen) |guessed| {
        self.replace(c, field, range, guessed);
    } else if (is_added) {
        self.checker.addWord(word) catch {
            self.has_failed = true;
            field.focus();
            return;
        };
        self.learned(field);
    } else if (is_ignored) {
        self.checker.ignoreWord(word);
        self.learned(field);
    }
}

/// Some layouts have the semicolon on Shift.
fn takeShortcut(c: *ui.Context, os: shortcuts.Os) bool {
    const key = shortcuts.spellingKey(os);
    return c.shortcut(.{ .key = key, .cmd = true }) or key == ';' and c.shortcut(.{ .key = key, .cmd = true, .shift = true });
}

fn button(self: *Spellcheck, c: *ui.Context, sys: design.System, label: Text, name: Text, variant: @FieldType(ui.ButtonOptions, "variant")) bool {
    const index: u32 = @intCast(c.nodes.items.len);
    ui.key(c, c.print("spelling:{d}", .{self.button_count}));
    const it = ui.button(c, label, .{ .variant = variant, .size = sys.size(.label), .focusable = true });
    ui.access.describe(c, index, .{ .role = .button, .label = name });
    self.buttons[self.button_count] = it.id;
    self.button_count += 1;
    return it.clicked;
}

fn guess(self: *Spellcheck, word: Text) void {
    const key = hashOf(word);
    if (self.guessed == key) return;
    self.guessed = key;
    _ = self.arena.reset(.retain_capacity);
    self.guesses = self.checker.suggestions(self.arena.allocator(), word, max_guesses) catch &.{};
}

/// The dictionary has one word more.
fn learned(self: *Spellcheck, field: *ui.TextBuffer) void {
    self.verdicts.clearRetainingCapacity();
    self.is_stale = true;
    self.target = null;
    field.focus();
}

fn replace(self: *Spellcheck, c: *ui.Context, field: *ui.TextBuffer, range: ByteRange, word: Text) void {
    const edit = c.edits.getPtr(self.field) orelse return;
    const anchor = moved(edit.anchor, range, word.len);
    const caret = moved(edit.caret, range, word.len);
    if (field.replace(range.start, range.end, word) == word.len) field.want_selection = .{ anchor, caret };
    self.target = null;
    field.focus();
    c.changed = true;
}

/// Where a place in the text is once `range` has `len` bytes.
fn moved(at: usize, range: ByteRange, len: usize) usize {
    return if (at <= range.start) at else if (at < range.end) range.start + len else at - range.end + range.start + len;
}
