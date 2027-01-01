//! The own name and picture in the settings, as every other user sees them. Both come from the
//! server each time, so a change shows once it is there.
const std = @import("std");
const i18n = @import("../i18n.zig");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const design = @import("../design.zig");
const Inbox = @import("../Inbox.zig");
const Avatars = @import("Avatars.zig");
const Profile = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

/// Servers refuse longer ones, Synapse from 256.
const max_name = 255;

/// The last answer, which has the profile. Null until then.
known: ?Inbox.Action = null,
name: ui.TextBuffer = .{},
/// The running request.
running: ?u64 = null,
/// Asked for since the settings or the card of the user opened.
asked: bool = false,
notice: ?[]u8 = null,
/// Of the last frame, for the texts that are kept.
locale: i18n.Locale = .en,

pub fn deinit(self: *Profile) void {
    if (self.known) |*action| action.deinit();
    if (self.notice) |text| gpa.free(text);
    self.name.deinit();
    self.* = .{};
}

fn say(self: *Profile, comptime format: Text, args: anytype) void {
    if (self.notice) |text| gpa.free(text);
    self.notice = self.locale.allocPrint(gpa, format, args) catch null;
}

fn submit(self: *Profile, worker: *Inbox.Worker, request: Inbox.Action.Request) void {
    if (self.running != null) return;
    self.running = worker.submit(request);
    if (self.running == null) self.say(i18n.mark("Could not queue the request."), .{});
}

/// Uploads a picture and shows it to everyone.
pub fn setPicture(self: *Profile, worker: *Inbox.Worker, path: Text) void {
    if (self.notice) |text| gpa.free(text);
    self.notice = null;
    self.submit(worker, .{ .set_avatar = .{ .path = path } });
}

/// Takes the answer to a request of this. False for any other action, which the caller keeps.
pub fn complete(self: *Profile, worker: *Inbox.Worker, action: *Inbox.Action) bool {
    if (self.running != action.id) return false;
    self.running = null;
    switch (action.outcome.?) {
        .profile => |profile| {
            const text = std.mem.trim(u8, self.name.text(), " \t\r\n");
            const before = if (self.known) |old| old.outcome.?.profile.display_name orelse "" else "";
            const name = profile.display_name orelse "";
            // What is being typed stays.
            if (std.mem.eql(u8, text, before) or std.mem.eql(u8, text, name)) self.name.set(name);
            if (self.known) |*old| old.deinit();
            self.known = action.*;
            return true;
        },
        .failed => |failure| switch (failure.kind) {
            .file => self.say(i18n.mark("This file cannot be read, or is no picture that can be used."), .{}),
            .too_large => self.say(i18n.mark("The picture is too large."), .{}),
            else => |kind| self.say(i18n.mark("That did not work: {s}"), .{self.locale.tr(kind.text())}),
        },
        else => self.submit(worker, .own_profile),
    }
    action.deinit();
    return true;
}

/// Asks the server once, until `asked` is taken back.
pub fn load(self: *Profile, worker: *Inbox.Worker) void {
    if (self.asked or !worker.ready or worker.offline) return;
    self.asked = true;
    self.submit(worker, .own_profile);
}

pub fn view(self: *Profile, c: *ui.Context, sys: design.System, worker: *Inbox.Worker, avatars: *Avatars, user_id: Text) void {
    self.locale = sys.locale;
    self.load(worker);
    const tk = sys.tokens;
    const known = if (self.known) |action| action.outcome.?.profile else null;
    const idle = self.running == null and known != null and !worker.offline;
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(14);
        defer row.end();
        const box = ui.div(c).size(64, 64).rounded(sys.radius).bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
        if (!avatars.picture(c, box, if (known) |profile| profile.avatar_url else null, 64, sys.radius)) design.icon(c, .users, 24, sys.theme.text);
        box.end();
        const column = ui.div(c).column().grow().gap(6);
        defer column.end();
        const name = std.mem.trim(u8, if (known) |profile| profile.display_name orelse "" else "", " \t\r\n");
        const words = ui.div(c).column().wFull().gap(2);
        ui.text(c, design.clip(if (name.len > 0) name else design.localpart(user_id)), .{ .size = sys.size(.title), .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, design.clip(user_id), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
        words.end();
        const buttons = ui.div(c).row().wFull().gap(6).wrapRows(6);
        defer buttons.end();
        _ = sys.anchor(c, "Change picture…");
        if (ui.button(c, sys.t("Change picture…"), .{ .variant = .secondary, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked) self.pick(worker);
        if (known != null and known.?.avatar_url != null and
            ui.button(c, sys.t("Remove picture"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true, .disabled = !idle }).clicked) self.submit(worker, .remove_avatar);
    }
    _ = sys.anchor(c, "Display name");
    ui.text(c, sys.t("Display name"), .{ .size = sys.size(.label), .weight = .medium });
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const box = ui.div(c).w(0).grow();
        const enter = ui.textField(c, &self.name, .{ .placeholder = sys.t("Shown instead of your Matrix ID"), .width = .fill, .size = sys.size(.body) }).submitted;
        box.end();
        const text = std.mem.trim(u8, self.name.text(), " \t\r\n");
        const changed = known != null and !std.mem.eql(u8, text, known.?.display_name orelse "");
        const pressed = ui.button(c, sys.t("Save name"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = !idle or !changed or text.len > max_name }).clicked;
        if ((pressed or enter) and idle and changed and text.len <= max_name) {
            self.say("", .{});
            self.submit(worker, .{ .set_display_name = text });
        }
    }
    const hint: Text = if (worker.offline) sys.t("You are offline.") else if (self.running != null) sys.t("Working…") else if (self.notice) |text| text else "";
    ui.text(c, if (hint.len > 0) hint else sys.t("Everyone who shares a room with you sees your name and picture, and the server may show them to others. They are never encrypted. A photo is sent as it is, also with the place if the camera saved it."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
}

fn pick(self: *Profile, worker: *Inbox.Worker) void {
    const picked = nanoui.dialog.open(gpa, .{ .title = i18n.mark("Choose a picture"), .files = true, .multiple = false }) catch return self.say(i18n.mark("The dialog to open files is not available on this system."), .{});
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    if (paths.len > 0) self.setPicture(worker, paths[0]);
}
