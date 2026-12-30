//! A dialog over the workspace: a title, what the caller draws, and a row of buttons. While it is
//! drawn nothing behind it can be clicked or reached with Tab. The caller owns whether it is open.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Dialog = @This();
const Text = []const u8;

const title_h = 52;
const subtitle_h = 18;
const footer_h = 56;

pub const Options = struct {
    key: Text,
    title: Text,
    /// One line under the title.
    subtitle: ?Text = null,
    /// A question or a short form, a longer list, or a page of its own that takes most of the window.
    size: enum { compact, medium, wide } = .compact,
    /// Something it asked for is on its way, so a click beside it is no way out. The close button and
    /// Escape always are: no answer may ever come.
    busy: bool = false,
    /// False for content that has its own padding and scrolls by itself.
    scroll: bool = true,
    /// What went wrong, above the content.
    failure: ?Text = null,
};

backdrop: ui.Div,
panel: ui.Div,
/// The content, and then the footer.
part: ui.Div,
/// The user wants it gone.
closed: bool,

pub fn begin(c: *ui.Context, sys: design.System, options: Options) Dialog {
    const tk = sys.tokens;
    const narrow = c.size.w < design.space.compact_breakpoint;
    const wide = options.size == .wide;
    const margin: f32 = if (narrow) 8 else 24;
    const h = @min(820, c.size.h - 2 * margin);
    const top = if (wide) (c.size.h - h) / 2 else if (narrow) margin else @max(margin, @min(80, c.size.h / 10));
    const w: f32 = switch (options.size) {
        .compact => 460,
        .medium => 560,
        .wide => 1000,
    };
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    ui.key(c, options.key);
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(top).occlude();
    var closed = c.interact(backdrop.index, .{}).clicked and !options.busy;
    var panel = ui.div(c).column().w(@min(w, c.size.w - 2 * margin)).rounded(design.radii.md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().occlude();
    if (wide) panel = panel.h(h);

    const head_h: f32 = title_h + @as(f32, if (options.subtitle != null) subtitle_h else 0);
    {
        const head = ui.div(c).row().wFull().h(head_h).px(18).itemsCenter().gap(10);
        defer head.end();
        {
            const names = ui.div(c).column().grow().minW(0).gap(2);
            defer names.end();
            const title = ui.div(c).wFull();
            ui.access.describe(c, title.index, .{ .role = .static_text, .label = options.title, .header = true, .level = 2 });
            ui.text(c, options.title, .{ .size = sys.size(.title), .weight = .semibold, .truncate = .ellipsis });
            title.end();
            if (options.subtitle) |text| ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
        }
        if (design.iconButton(c, "dialog-close", .close, false, sys, sys.t("Close (Escape)"))) closed = true;
    }
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) closed = true;
    design.hLine(c, tk.outline_variant);

    ui.key(c, "dialog-content");
    var content = ui.div(c).column().wFull();
    if (wide) content = content.grow();
    // A column does not shrink what is in it, so the rest of the height is counted here.
    if (options.scroll) {
        if (!wide) content = content.maxH(@max(60, c.size.h - top - margin - head_h - footer_h - 2));
        content = content.scrollY().p(18).gap(14);
    }
    if (options.failure) |text| {
        ui.key(c, "dialog-failure");
        const box = ui.div(c).row().wFull().px(12).py(9).gap(8).rounded(sys.radius).bg(tk.error_container).border(tk.@"error").borderW(1);
        defer box.end();
        design.icon(c, .warning, 15, tk.on_error_container);
        const words = ui.div(c).column().grow().minW(0);
        ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_error_container, .wrap = true });
        words.end();
    }
    return .{ .backdrop = backdrop, .panel = panel, .part = content, .closed = closed };
}

/// Ends the content. What is drawn next are the buttons, at the right.
pub fn footer(self: *Dialog, c: *ui.Context, sys: design.System) void {
    self.part.end();
    design.hLine(c, sys.tokens.outline_variant);
    ui.key(c, "dialog-footer");
    self.part = ui.div(c).row().wFull().h(footer_h).px(18).itemsCenter().justifyEnd().gap(8);
}

pub fn end(self: Dialog) void {
    self.part.end();
    self.panel.end();
    self.backdrop.end();
}

/// A labeled field, with what is wrong with its text under it. True once Enter is pressed.
pub fn field(c: *ui.Context, sys: design.System, text: *ui.TextBuffer, label: Text, hint: Text, problem: ?Text) bool {
    const group = ui.div(c).column().wFull().gap(5);
    defer group.end();
    const entered = sys.field(c, text, label, hint, false);
    if (problem) |words| ui.text(c, words, .{ .size = sys.size(.label), .color = sys.tokens.@"error", .wrap = true });
    return entered;
}
