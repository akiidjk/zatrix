//! The invites section of the room list, and what the user already answered. Names and IDs come
//! from strangers: they are only drawn as text, cut to a bounded single line.
const std = @import("std");
const ui = @import("nanoui").ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Invites = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// The longest Matrix identifier.
const max_len = 255;

answers: std.ArrayList(Answer) = .empty,

const Answer = struct {
    room_id: []u8,
    action_id: u64,
    accept: bool,
    /// Null while the request is pending or done. Both keep the buttons disabled.
    failure: ?Inbox.Action.Failure.Kind = null,
};

pub const Choice = struct { room_id: Text, accept: bool };

pub fn deinit(self: *Invites) void {
    for (self.answers.items) |a| gpa.free(a.room_id);
    self.answers.deinit(gpa);
}

fn find(self: *Invites, room_id: Text) ?*Answer {
    for (self.answers.items) |*a| if (std.mem.eql(u8, a.room_id, room_id)) return a;
    return null;
}

/// Remembers the request of a choice. A null `action_id` means the worker refused it.
pub fn answered(self: *Invites, choice: Choice, action_id: ?u64) void {
    const answer = self.find(choice.room_id) orelse blk: {
        const id = gpa.dupe(u8, choice.room_id) catch return;
        self.answers.append(gpa, .{ .room_id = id, .action_id = 0, .accept = false }) catch return gpa.free(id);
        break :blk &self.answers.items[self.answers.items.len - 1];
    };
    answer.action_id = action_id orelse 0;
    answer.accept = choice.accept;
    answer.failure = if (action_id == null) .internal else null;
}

/// Returns false if the action did not come from an invite.
pub fn complete(self: *Invites, action_id: u64, outcome: Inbox.Action.Outcome) bool {
    for (self.answers.items) |*a| {
        if (a.action_id != action_id) continue;
        if (outcome == .failed) a.failure = outcome.failed.kind;
        return true;
    }
    return false;
}

/// Forgets answers whose invite is gone. Returns the ID of an accepted room that sync delivered,
/// which the caller frees.
pub fn settle(self: *Invites, invites: []const Inbox.Invite, rooms: []const Inbox.Room) ?[]u8 {
    var index: usize = 0;
    next: while (index < self.answers.items.len) {
        const answer = self.answers.items[index];
        for (invites) |invite| if (std.mem.eql(u8, invite.room_id, answer.room_id)) {
            index += 1;
            continue :next;
        };
        _ = self.answers.orderedRemove(index);
        if (answer.accept) for (rooms) |room| if (std.mem.eql(u8, room.id, answer.room_id)) return answer.room_id;
        gpa.free(answer.room_id);
    }
    return null;
}

/// The first line of `text`, at most `max_len` bytes.
fn clip(text: Text) Text {
    var end: usize = 0;
    while (end < text.len and end <= max_len and !std.ascii.isControl(text[end])) end += 1;
    if (end > max_len) {
        end = max_len;
        while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    }
    return text[0..end];
}

pub fn view(self: *Invites, c: *ui.Context, sys: design.System, invites: []const Inbox.Invite) ?Choice {
    if (invites.len == 0) return null;
    const tk = sys.tokens;
    var choice: ?Choice = null;
    ui.text(c, "Invites", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
    for (invites) |invite| {
        const answer = self.find(invite.room_id);
        const pending = answer != null and answer.?.failure == null;
        ui.key(c, c.print("invite:{s}", .{invite.room_id}));
        const card = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).border(tk.outline_variant).borderW(1);
        defer card.end();
        ui.text(c, clip(invite.title), .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
        // Wrapped, never cut: the ID is what tells the user who is asking.
        ui.text(c, if (invite.inviter) |id| clip(id) else "Unknown inviter", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
        if (answer) |a| if (a.failure) |kind| {
            ui.text(c, c.print("Action failed: {s}", .{@tagName(kind)}), .{ .size = 11, .color = tk.info, .wrap = true });
        };
        const buttons = ui.div(c).row().wFull().gap(6);
        defer buttons.end();
        for ([_]Text{ "Accept", "Decline" }, [_]bool{ true, false }) |label, accept| {
            if (ui.button(c, label, .{ .variant = if (accept) .primary else .secondary, .size = 12, .disabled = pending, .focusable = true }).clicked) {
                choice = .{ .room_id = invite.room_id, .accept = accept };
            }
        }
    }
    return choice;
}
