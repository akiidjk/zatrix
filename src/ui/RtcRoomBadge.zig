//! Marks a room that is there for its call, with how many users are in it. Has the icons of calls too.
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
pub const RtcSummary = @import("../calls/RtcContracts.zig").RtcSummary;
const Text = []const u8;

pub const Icon = enum {
    call_room,
    microphone_off,
    camera,
    camera_off,
    hang_up,

    fn bytes(self: Icon) Text {
        const head = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\">";
        return switch (self) {
            .call_room => head ++ "<path d=\"M11 5L6 9H3v6h3l5 4z\"/><path d=\"M15 9a4 4 0 0 1 0 6\"/><path d=\"M18 6a8 8 0 0 1 0 12\"/></svg>",
            .microphone_off => head ++ "<path d=\"M9 9v3a3 3 0 0 0 5 2.200\"/><path d=\"M15 10V5a3 3 0 0 0-5.800-1\"/><path d=\"M5 11a7 7 0 0 0 11.500 5.400\"/><path d=\"M19 11a7 7 0 0 1-.6 2.800\"/><line x1=\"12\" y1=\"18\" x2=\"12\" y2=\"22\"/><line x1=\"3\" y1=\"3\" x2=\"21\" y2=\"21\"/></svg>",
            .camera => head ++ "<rect x=\"2\" y=\"6\" width=\"13\" height=\"12\" rx=\"2\"/><path d=\"M15 11l7-4v10l-7-4z\"/></svg>",
            .camera_off => head ++ "<path d=\"M10 6h3a2 2 0 0 1 2 2v3l7-4v10l-3-1.700\"/><path d=\"M15 15.500V16a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2\"/><line x1=\"3\" y1=\"3\" x2=\"21\" y2=\"21\"/></svg>",
            .hang_up => head ++ "<path d=\"M3 15c-1.500-1.500-1.500-3 0-4.500 5-4.500 13-4.500 18 0 1.500 1.500 1.500 3 0 4.500l-1.500 1c-.6.4-1.200.3-1.600-.2L16 13.500v-2.200a13 13 0 0 0-8 0v2.200l-1.900 2.300c-.4.5-1 .6-1.600.2z\"/></svg>",
        };
    }
};

pub fn icon(c: *ui.Context, kind: Icon, size: f32, color: ui.Color) void {
    _ = ui.svg(c, .{ .key = c.print("rtc-{t}", .{kind}), .bytes = kind.bytes(), .size = size, .color = color });
}

/// The icon in front of the name of a call room.
pub fn mark(c: *ui.Context, sys: design.System, size: f32) void {
    const box = ui.div(c);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .image, .label = sys.t("Voice and video room") });
    icon(c, .call_room, size, sys.tokens.on_surface_variant);
}

/// "3 in the call", or null while nobody knows.
pub fn countText(c: *ui.Context, sys: design.System, summary: RtcSummary) ?Text {
    const count = summary.participant_count orelse return null;
    return if (count == 0) sys.t("Nobody is in the call") else sys.fmt(c, "{d} in the call", .{count});
}

/// What the label of a room with a call says after its name, where it is not made of what is in the row.
/// `is_call` is for a room that is there for its call.
pub fn rowLabel(c: *ui.Context, sys: design.System, summary: ?RtcSummary, is_call: bool) Text {
    const known = summary orelse return "";
    const kind = if (is_call) c.print(", {s}", .{sys.t("Voice and video room")}) else "";
    const count = if ((known.participant_count orelse 0) > 0) countText(c, sys, known) else null;
    return if (count) |words| c.print("{s}, {s}", .{ kind, words }) else kind;
}

/// How many users are in the call. Draws nothing for an empty call, nor while nobody knows.
pub fn view(c: *ui.Context, sys: design.System, summary: RtcSummary) void {
    const count = summary.participant_count orelse return;
    if (count == 0) return;
    const box = ui.div(c);
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .static_text, .label = if (summary.joined_locally) sys.fmt(c, "{d} in the call, with you", .{count}) else countText(c, sys, summary).? });
    pill(c, sys, summary);
}

/// The same for a row that is one button, whose label is what is in it.
pub fn pill(c: *ui.Context, sys: design.System, summary: RtcSummary) void {
    const count = summary.participant_count orelse return;
    if (count == 0) return;
    const tone = design.toneColors(sys, if (summary.joined_locally) .success else .neutral);
    const box = ui.div(c).row().itemsCenter().gap(4).px(6).py(2).rounded(design.radii.sm).bg(tone.bg);
    defer box.end();
    design.icon(c, if (summary.has_screen_share) .monitor else .users, 12, tone.fg);
    const number: u32 = @intCast(c.nodes.items.len);
    ui.text(c, if (count > 99) "99+" else c.print("{d}", .{count}), .{ .size = sys.size(.caption), .weight = .semibold, .color = tone.fg });
    // A number alone tells a screen reader nothing.
    c.node(number).content.text.whole = countText(c, sys, summary).?;
}

pub const Look = enum { on, off, danger };
pub const Kind = union(enum) { call: Icon, app: design.Icon };

/// A round button of a call, large enough for a finger.
pub fn button(c: *ui.Context, sys: design.System, key: Text, kind: Kind, look: Look, side: f32, label: Text) bool {
    const tone = design.toneColors(sys, .danger);
    const bg, const fg = switch (look) {
        .on => .{ sys.tokens.surface_high, sys.theme.text },
        .off => .{ tone.bg, tone.fg },
        .danger => .{ tone.solid, tone.on_solid },
    };
    ui.key(c, key);
    const box = ui.div(c).size(side, side).rounded(side / 2).bg(bg).border(sys.tokens.outline_variant).borderW(1).center().hover(bg.mix(fg, 0.14)).control().tooltip(label, .{});
    ui.access.describe(c, box.index, .{ .role = .button, .label = label });
    const it = c.interact(box.index, .{ .focusable = true });
    switch (kind) {
        .call => |call| icon(c, call, @round(side * 0.45), fg),
        .app => |app| design.icon(c, app, @round(side * 0.45), fg),
    }
    box.end();
    if (it.clicked) c.changed = true;
    return it.clicked;
}

pub fn microphoneButton(c: *ui.Context, sys: design.System, key: Text, is_on: bool, side: f32) bool {
    return button(c, sys, key, if (is_on) .{ .app = .microphone } else .{ .call = .microphone_off }, if (is_on) .on else .off, side, if (is_on) sys.t("Mute the microphone") else sys.t("Turn the microphone on"));
}
