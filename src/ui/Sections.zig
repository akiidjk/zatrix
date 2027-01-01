//! The parts of the room list: which one a room is in, their order, which are folded, and the dialog
//! that names, renames and deletes one of the user's own.
const std = @import("std");
const i18n = @import("../i18n.zig");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Dialog = @import("Dialog.zig");
const Rooms = Inbox.RoomActions;
const Element = Inbox.ElementSections;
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
        for (room.tags) |tag| if (Element.isTag(tag)) return .{ .kind = .custom, .tag = tag };
        if (room.tags.len > 0) return .{ .kind = .custom, .tag = room.tags[0] };
        return natural(room);
    }

    /// Where a room is that nobody put anywhere.
    pub fn natural(room: Inbox.Room) Section {
        return .{ .kind = if (isDirect(room)) .direct else .rooms };
    }

    pub fn eql(self: Section, other: Section) bool {
        return self.kind == other.kind and std.mem.eql(u8, self.tag, other.tag);
    }

    /// `own` has the names of the sections that Element has too.
    pub fn label(self: Section, own: []const Element.Section) Text {
        return if (self.kind == .custom) design.clip(nameOf(own, self.tag)) else self.kind.label();
    }

    /// What to show. The name that a user gave is not a text of the app.
    pub fn title(self: Section, sys: design.System, own: []const Element.Section) Text {
        return if (self.kind == .custom) self.label(own) else sys.tr(self.label(own));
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

pub fn nameOf(own: []const Element.Section, tag: Text) Text {
    return if (Element.indexOf(own, tag)) |index| own[index].name else Rooms.tagName(tag);
}

/// The order of two of the user's own sections: those of Element as they are there, then the others by name.
pub fn compareTags(own: []const Element.Section, x: Text, y: Text) std.math.Order {
    const by_place = std.math.order(Element.indexOf(own, x) orelse own.len, Element.indexOf(own, y) orelse own.len);
    if (by_place != .eq) return by_place;
    return if (Rooms.lessThan({}, x, y)) .lt else if (Rooms.lessThan({}, y, x)) .gt else .eq;
}

pub fn isDirect(room: Inbox.Room) bool {
    // Without a name and listed by no client, it can only be named after its other user.
    return room.direct_user != null or (room.title.len > 0 and room.title[0] == '@');
}

const movable = 4;
const max_created = 16;

/// The name of a section that is only a tag, as before Zatrix shared them with Element. The settings
/// keep it, as no room may have its tag anymore.
pub const Name = struct {
    pub const max = 64;

    len: u8 = 0,
    bytes: [max]u8 = @splat(0),

    fn of(name: Text) ?Name {
        if (name.len == 0 or name.len > max) return null;
        var result: Name = .{ .len = @intCast(name.len) };
        @memcpy(result.bytes[0..name.len], name);
        return result;
    }

    pub fn text(self: *const Name) Text {
        return self.bytes[0..self.len];
    }

    pub fn jsonStringify(self: *const Name, w: anytype) !void {
        try w.write(self.text());
    }

    /// An unusable name leaves its place free.
    pub fn jsonParseFromValue(a: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) !Name {
        if (value != .string) return .{};
        const tag = try Rooms.customTag(a, value.string) orelse return .{};
        return of(Rooms.tagName(tag)) orelse .{};
    }
};

/// What the settings keep.
pub const Choices = struct {
    /// Low priority is always last.
    order: [movable]Kind = .{ .favourites, .direct, .rooms, .custom },
    /// Hashes of the folded sections, the newest last. 0 is a free place.
    // ponytail: the oldest of more than 32 opens again.
    folded: [32]u32 = @splat(0),
    /// The sections that are only a tag, which stay without a room. An empty name is a free place.
    // ponytail: shared by all accounts of this device, like every other setting.
    created: [max_created]Name = @splat(.{}),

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

    pub fn isFoldedSubSpace(self: *const Choices, id: Text) bool {
        return std.mem.findScalar(u32, &self.folded, subSpaceHash(id)) != null;
    }

    pub fn toggle(self: *Choices, section: Section) void {
        self.toggleHash(section.hash());
    }

    pub fn toggleSubSpace(self: *Choices, id: Text) void {
        self.toggleHash(subSpaceHash(id));
    }

    fn toggleHash(self: *Choices, hash: u32) void {
        const at = std.mem.findScalar(u32, &self.folded, hash);
        const from = at orelse 0;
        std.mem.copyForwards(u32, self.folded[from .. self.folded.len - 1], self.folded[from + 1 ..]);
        // Taking one away leaves its place to the older ones, so that the free places stay first.
        if (at != null) {
            std.mem.copyBackwards(u32, self.folded[1..], self.folded[0 .. self.folded.len - 1]);
            self.folded[0] = 0;
        } else self.folded[self.folded.len - 1] = hash;
    }

    /// Never 0, and distinct from `Section.hash`.
    fn subSpaceHash(id: Text) u32 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update("subspace");
        hasher.update(&.{0});
        hasher.update(id);
        return @max(1, @as(u32, @truncate(hasher.final())));
    }

    /// Puts `kind` where `target` is now.
    pub fn place(self: *Choices, kind: Kind, target: Kind) void {
        const from = std.mem.findScalar(Kind, &self.order, kind) orelse return;
        const to = std.mem.findScalar(Kind, &self.order, target) orelse return;
        const step: isize = if (to > from) 1 else -1;
        var at: isize = @intCast(from);
        while (at != @as(isize, @intCast(to))) : (at += step) std.mem.swap(Kind, &self.order[@intCast(at)], &self.order[@intCast(at + step)]);
    }

    /// Keeps the section without a room. False if there are too many.
    pub fn create(self: *Choices, tag: Text) bool {
        const name = Name.of(Rooms.tagName(tag)) orelse return false;
        var free: ?*Name = null;
        for (&self.created) |*known| {
            if (std.meta.eql(known.*, name)) return true;
            if (known.len == 0 and free == null) free = known;
        }
        (free orelse return false).* = name;
        return true;
    }

    pub fn isCreated(self: *const Choices, tag: Text) bool {
        return for (&self.created) |*known| {
            if (known.len > 0 and std.mem.eql(u8, known.text(), Rooms.tagName(tag))) break true;
        } else false;
    }

    pub fn forget(self: *Choices, tag: Text) void {
        for (&self.created) |*known| if (known.len > 0 and std.mem.eql(u8, known.text(), Rooms.tagName(tag))) {
            known.* = .{};
        };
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

/// The tag of every section that the user made, sorted: `own`, those that some room has, and the ones
/// that the settings keep.
pub fn customTags(a: std.mem.Allocator, rooms: []const Inbox.Room, choices: *const Choices, own: []const Element.Section) error{OutOfMemory}![]const Text {
    var found: std.ArrayList(Text) = .empty;
    for (own) |section| try found.append(a, section.tag);
    for (&choices.created) |*name| if (name.len > 0) try found.append(a, try std.mem.concat(a, u8, &.{ "u.", name.text() }));
    for (rooms) |room| next: for (room.tags) |tag| {
        for (found.items) |known| if (std.mem.eql(u8, known, tag)) continue :next;
        try found.append(a, tag);
    };
    std.mem.sort(Text, found.items, own, struct {
        fn isBefore(sections: []const Element.Section, x: Text, y: Text) bool {
            return compareTags(sections, x, y) == .lt;
        }
    }.isBefore);
    return found.items;
}

/// The order of the sections, for the settings.
pub fn settings(c: *ui.Context, sys: design.System, choices: *Choices) void {
    const card = design.sectionCard(c, sys);
    defer card.end();
    _ = sys.anchor(c, "Room list");
    ui.text(c, sys.t("Room list"), .{ .size = sys.size(.title), .weight = .semibold });
    ui.text(c, sys.t("Low priority is always last. Click a heading in the list to fold its rooms, or drag it to another place."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
    for (choices.order, 0..) |kind, index| {
        ui.key(c, c.print("section-order:{t}", .{kind}));
        const row = ui.div(c).row().wFull().itemsCenter().gap(4);
        defer row.end();
        ui.text(c, sys.tr(kind.label()), .{ .size = sys.size(.body), .color = sys.theme.text });
        ui.spacer(c);
        if (index > 0 and design.iconButton(c, "up", .chevron_up, false, sys, sys.fmt(c, "Move {s} up", .{sys.tr(kind.label())}))) {
            std.mem.swap(Kind, &choices.order[index], &choices.order[index - 1]);
        }
        if (index + 1 < movable and design.iconButton(c, "down", .chevron_down, false, sys, sys.fmt(c, "Move {s} down", .{sys.tr(kind.label())}))) {
            std.mem.swap(Kind, &choices.order[index], &choices.order[index + 1]);
        }
    }
}

const Question = union(enum) {
    /// For the room that gets it, or for none yet.
    create: ?[]u8,
    /// The tag of the section.
    rename: []u8,
    delete: []u8,
};

pub const Answer = union(enum) {
    create: struct { room: ?Text, name: Text },
    /// The tag of the section and its new name.
    rename: struct { from: Text, name: Text },
    delete: Text,
};

/// What the open dialog asks.
question: ?Question = null,
name: ui.TextBuffer = .{},

pub fn isOpen(self: *const Sections) bool {
    return self.question != null;
}

fn drop(self: *Sections) void {
    switch (self.question orelse return) {
        .create => |room| if (room) |id| gpa.free(id),
        .rename, .delete => |tag| gpa.free(tag),
    }
    self.question = null;
}

pub fn deinit(self: *Sections) void {
    self.drop();
    self.name.deinit();
    self.* = .{};
}

/// Asks for the name of a new section, which `room` goes into.
pub fn open(self: *Sections, c: *ui.Context, room: ?Text) void {
    self.ask(c, .{ .create = if (room) |id| gpa.dupe(u8, id) catch return else null }, "");
}

pub fn openRename(self: *Sections, c: *ui.Context, tag: Text, own: []const Element.Section) void {
    self.ask(c, .{ .rename = gpa.dupe(u8, tag) catch return }, nameOf(own, tag));
}

pub fn openDelete(self: *Sections, c: *ui.Context, tag: Text) void {
    self.ask(c, .{ .delete = gpa.dupe(u8, tag) catch return }, "");
}

fn ask(self: *Sections, c: *ui.Context, question: Question, name: Text) void {
    self.drop();
    self.question = question;
    self.name.set(name);
    if (question != .delete) self.name.focus();
    c.changed = true;
}

pub fn close(self: *Sections, c: *ui.Context) void {
    self.drop();
    c.changed = true;
}

/// What the user decided, in the memory of the dialog and the frame. The caller closes it then.
pub fn view(self: *Sections, c: *ui.Context, sys: design.System, own: []const Element.Section) ?Answer {
    const question = self.question orelse return null;
    var dialog = Dialog.begin(c, sys, .{ .key = "new-section", .title = switch (question) {
        .create => sys.t("New section"),
        .rename => sys.t("Rename section"),
        .delete => sys.t("Delete section?"),
    } });
    defer dialog.end();
    if (question == .delete) {
        ui.text(c, sys.fmt(c, "{s} goes away on all of your devices. Its rooms stay, and go back to the other sections.", .{design.clip(nameOf(own, question.delete))}), .{ .size = sys.size(.body), .wrap = true });
        dialog.footer(c, sys);
        if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
        const pressed = ui.button(c, sys.t("Delete section"), .{ .variant = .danger, .size = sys.size(.body), .focusable = true }).clicked;
        if (dialog.closed) self.close(c) else if (pressed) return .{ .delete = question.delete };
        return null;
    }
    const trimmed = std.mem.trim(u8, self.name.text(), " \t\r\n");
    const tag = if (trimmed.len <= Name.max) Rooms.customTag(c.alloc(), trimmed) catch null else null;
    const entered = Dialog.field(c, sys, &self.name, sys.t("Name"), sys.t("Work"), if (tag == null and trimmed.len > 0) sys.t("This name is too long or has characters that do not fit.") else null);
    if (question == .create) ui.text(c, sys.t("Element shows it too. Drag rooms onto it to fill it."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .wrap = true });
    dialog.footer(c, sys);
    if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.body), .focusable = true }).clicked) dialog.closed = true;
    const pressed = ui.button(c, if (question == .create) sys.t("Create section") else sys.t("Rename"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true, .disabled = tag == null }).clicked;
    if (dialog.closed) {
        self.close(c);
        return null;
    }
    if (tag == null or !(entered or pressed)) return null;
    return switch (question) {
        .create => |room| .{ .create = .{ .room = room, .name = trimmed } },
        .rename => |from| .{ .rename = .{ .from = from, .name = trimmed } },
        .delete => unreachable,
    };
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

test "sections made here stay without a room, move, and have usable names whatever the file says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var choices: Choices = .{};
    try std.testing.expect(choices.create("u.Work") and choices.create("u.Work") and choices.create("u.Art"));
    const tags = try customTags(a, &.{.{ .id = "!a:x", .title = "", .tags = &.{ "u.Work", "u.Beta" } }}, &choices, &.{});
    try std.testing.expectEqual(3, tags.len);
    for ([_]Text{ "u.Art", "u.Beta", "u.Work" }, tags) |wanted, tag| try std.testing.expectEqualStrings(wanted, tag);
    choices.forget("u.Work");
    try std.testing.expectEqual(1, (try customTags(a, &.{}, &choices, &.{})).len);
    try std.testing.expect(!choices.create(&("u.".* ++ @as([Name.max + 1]u8, @splat('x')))));
    for (0..max_created) |index| _ = choices.create(try std.fmt.allocPrint(a, "u.{d}", .{index}));
    try std.testing.expect(!choices.create("u.one too many"));

    choices = .{};
    choices.place(.custom, .favourites);
    try std.testing.expectEqual([_]Kind{ .custom, .favourites, .direct, .rooms }, choices.order);
    choices.place(.custom, .direct);
    try std.testing.expectEqual([_]Kind{ .favourites, .direct, .custom, .rooms }, choices.order);
    choices.place(.low_priority, .direct);
    choices.place(.custom, .low_priority);
    try std.testing.expectEqual([_]Kind{ .favourites, .direct, .custom, .rooms }, choices.order);

    _ = choices.create("u.Work \"1\"");
    const written = try std.json.Stringify.valueAlloc(a, choices.created, .{});
    // The settings go through values, too.
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, written, .{});
    const read = try std.json.parseFromValueLeaky([max_created]Name, a, value, .{});
    try std.testing.expectEqualDeep(choices.created, read);
    for ([_]std.json.Value{ .{ .integer = 7 }, .{ .string = "a\nb" }, .{ .string = &@as([80]u8, @splat('y')) } }) |bad| {
        try std.testing.expectEqual(0, (try Name.jsonParseFromValue(a, bad, .{})).len);
    }
}
