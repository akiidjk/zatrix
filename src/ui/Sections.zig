//! The parts of the room list: which one a room is in, their order, which are folded, and the dialog
//! that names a new one.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const Rooms = Inbox.RoomActions;
const Sections = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Kind = enum {
    favourites,
    direct,
    rooms,
    /// One section for each tag that the user made.
    custom,
    low_priority,

    pub fn label(self: Kind) Text {
        return switch (self) {
            .favourites => i18n.mark("Favourites"),
            .direct => i18n.mark("Direct messages"),
            .rooms => i18n.mark("Rooms"),
            .custom => i18n.mark("Your own sections"),
            .low_priority => i18n.mark("Low priority"),
        };
    }
};

pub const Section = struct {
    kind: Kind,
    /// The full name of the tag of a `custom` section.
    tag: Text = "",

    /// A room is in one section only, whatever tags it has.
    pub fn of(room: Inbox.Room) Section {
        if (room.favourite) return .{ .kind = .favourites };
        if (room.low_priority) return .{ .kind = .low_priority };
        if (room.tags.len > 0) return .{ .kind = .custom, .tag = room.tags[0] };
        return .{ .kind = if (isDirect(room)) .direct else .rooms };
    }

    pub fn eql(self: Section, other: Section) bool {
        return self.kind == other.kind and std.mem.eql(u8, self.tag, other.tag);
    }

    pub fn label(self: Section) Text {
        return if (self.kind == .custom) design.clip(Rooms.tagName(self.tag)) else self.kind.label();
    }

    /// Never 0. The names of the tags are account data, so the settings do not keep them.
    fn hash(self: Section) u32 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(@tagName(self.kind));
        hasher.update(&.{0});
        hasher.update(self.tag);
        return @max(1, @as(u32, @truncate(hasher.final())));
    }
};

pub fn isDirect(room: Inbox.Room) bool {
    // Without a name and listed by no client, it can only be named after its other user.
    return room.direct_user != null or (room.title.len > 0 and room.title[0] == '@');
}

const movable = 4;

/// What the settings keep.
pub const Choices = struct {
    /// Low priority is always last.
    order: [movable]Kind = .{ .favourites, .direct, .rooms, .custom },
    /// Hashes of the folded sections, the newest last. 0 is a free place.
    // ponytail: the oldest of more than 32 opens again.
    folded: [32]u32 = @splat(0),

    /// The file can be damaged or edited by hand.
    pub fn valid(self: Choices) Choices {
        var next = self;
        for (std.enums.values(Kind)) |kind| {
            const wanted: usize = @intFromBool(kind != .low_priority);
            if (std.mem.countScalar(Kind, &self.order, kind) != wanted) next.order = (Choices{}).order;
        }
        return next;
    }

    pub fn all(self: Choices) [movable + 1]Kind {
        return self.order ++ .{.low_priority};
    }

    pub fn isFolded(self: *const Choices, section: Section) bool {
        return std.mem.findScalar(u32, &self.folded, section.hash()) != null;
    }

    pub fn toggle(self: *Choices, section: Section) void {
        const hash = section.hash();
        const at = std.mem.findScalar(u32, &self.folded, hash);
        const from = at orelse 0;
        std.mem.copyForwards(u32, self.folded[from .. self.folded.len - 1], self.folded[from + 1 ..]);
        // Taking one away leaves its place to the older ones, so that the free places stay first.
        if (at != null) {
            std.mem.copyBackwards(u32, self.folded[1..], self.folded[0 .. self.folded.len - 1]);
            self.folded[0] = 0;
        } else self.folded[self.folded.len - 1] = hash;
    }

    /// Whether the section `x` is above `y`.
    pub fn isBefore(self: Choices, x: Section, y: Section) bool {
        if (x.kind != y.kind) {
            const order = self.all();
            return std.mem.findScalar(Kind, &order, x.kind).? < std.mem.findScalar(Kind, &order, y.kind).?;
        }
        return x.kind == .custom and Rooms.lessThan({}, x.tag, y.tag);
    }
};

/// Every tag that the user made and some room has, sorted.
pub fn customTags(a: std.mem.Allocator, rooms: []const Inbox.Room) error{OutOfMemory}![]const Text {
    var found: std.ArrayList(Text) = .empty;
    for (rooms) |room| next: for (room.tags) |tag| {
        for (found.items) |known| if (std.mem.eql(u8, known, tag)) continue :next;
        try found.append(a, tag);
    };
    std.mem.sort(Text, found.items, {}, Rooms.lessThan);
    return found.items;
}

/// The order of the sections, for the settings.
pub fn settings(c: *ui.Context, sys: design.System, choices: *Choices) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    ui.text(c, sys.t("Room list"), .{ .size = sys.scaleFont(16), .weight = .semibold });
    ui.text(c, sys.t("Low priority is always last. Click a heading in the list to fold its rooms."), .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true });
    for (choices.order, 0..) |kind, index| {
        ui.key(c, c.print("section-order:{t}", .{kind}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(4);
        defer row.end();
        ui.text(c, sys.tr(kind.label()), .{ .size = 13, .color = sys.theme.text });
        ui.spacer(c);
        if (index > 0 and design.iconButton(c, "up", .chevron_up, false, sys, sys.fmt(c, "Move {s} up", .{sys.tr(kind.label())}))) {
            std.mem.swap(Kind, &choices.order[index], &choices.order[index - 1]);
        }
        if (index + 1 < movable and design.iconButton(c, "down", .chevron_down, false, sys, sys.fmt(c, "Move {s} down", .{sys.tr(kind.label())}))) {
            std.mem.swap(Kind, &choices.order[index], &choices.order[index + 1]);
        }
    }
}

/// The room that gets the new section, while the dialog is open.
room: ?[]u8 = null,
name: ui.TextBuffer = .{},

pub fn deinit(self: *Sections) void {
    if (self.room) |id| gpa.free(id);
    self.name.deinit();
    self.* = .{};
}

pub fn open(self: *Sections, c: *ui.Context, room: Text) void {
    const copy = gpa.dupe(u8, room) catch return;
    if (self.room) |id| gpa.free(id);
    self.room = copy;
    self.name.set("");
    self.name.focus();
    c.changed = true;
}

pub fn close(self: *Sections, c: *ui.Context) void {
    if (self.room) |id| gpa.free(id);
    self.room = null;
    c.changed = true;
}

/// The tag of the new section, in the memory of the frame, once the user made it.
pub fn view(self: *Sections, c: *ui.Context, sys: design.System) ?Text {
    var dialog = Dialog.begin(c, sys, .{ .key = "new-section", .title = sys.t("New section") });
    defer dialog.end();
    const tag = Rooms.customTag(c.alloc(), self.name.text()) catch null;
    const is_empty = std.mem.trim(u8, self.name.text(), " \t\r\n").len == 0;
    const entered = Dialog.field(c, sys, &self.name, sys.t("Name"), sys.t("Work"), if (tag == null and !is_empty) sys.t("This name is too long or has characters that do not fit.") else null);
    ui.text(c, sys.t("Your other devices get it too. It is there as long as a room is in it."), .{ .size = 12, .color = sys.tokens.on_surface_variant, .wrap = true });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) dialog.closed = true;
    const pressed = ui.button(c, sys.t("Create section"), .{ .variant = .primary, .size = 13, .focusable = true, .disabled = tag == null }).clicked;
    if (dialog.closed) self.close(c) else if (entered or pressed) return tag;
    return null;
}

test "folding and moving sections survives damaged settings and more sections than there is room for" {
    var choices: Choices = .{};
    const work: Section = .{ .kind = .custom, .tag = "u.work" };
    const rooms: Section = .{ .kind = .rooms };
    choices.toggle(work);
    choices.toggle(rooms);
    try std.testing.expect(choices.isFolded(work) and choices.isFolded(rooms) and !choices.isFolded(.{ .kind = .direct }));
    choices.toggle(work);
    try std.testing.expect(!choices.isFolded(work) and choices.isFolded(rooms));
    choices.toggle(rooms);
    try std.testing.expectEqualDeep(Choices{}, choices);
    var names: [40][4]u8 = undefined;
    for (&names, 0..) |*name, index| {
        _ = try std.fmt.bufPrint(name, "u.{d:0>2}", .{index});
        choices.toggle(.{ .kind = .custom, .tag = name });
    }
    try std.testing.expect(!choices.isFolded(.{ .kind = .custom, .tag = &names[7] }));
    for (names[8..]) |*name| try std.testing.expect(choices.isFolded(.{ .kind = .custom, .tag = name }));

    choices.order = .{ .custom, .rooms, .direct, .favourites };
    try std.testing.expectEqual(choices.order, choices.valid().order);
    try std.testing.expect(choices.isBefore(work, rooms) and !choices.isBefore(.{ .kind = .low_priority }, rooms));
    for ([_][movable]Kind{ .{ .rooms, .rooms, .direct, .favourites }, .{ .low_priority, .rooms, .direct, .favourites } }) |damaged| {
        choices.order = damaged;
        try std.testing.expectEqual((Choices{}).order, choices.valid().order);
    }
}
