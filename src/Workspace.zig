const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const matrix = @import("matrix");
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const Echoes = @import("ui/Echoes.zig");
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const SpaceOverview = @import("ui/SpaceOverview.zig");
const Search = @import("ui/Search.zig");
const Invites = @import("ui/Invites.zig");
const ThreadView = @import("ui/ThreadView.zig");
const Media = @import("client/Media.zig");
const MediaFiles = @import("ui/MediaFiles.zig");
const ImageCache = @import("ui/ImageCache.zig");
const PictureViewer = @import("ui/PictureViewer.zig");
const Avatars = @import("ui/Avatars.zig");
const Profile = @import("ui/Profile.zig");
const ConnectionStates = @import("ui/ConnectionStates.zig");
const OnboardingEmpty = @import("ui/OnboardingEmpty.zig");
const Settings = @import("ui/Settings.zig");
const EncryptionSetup = @import("ui/EncryptionSetup.zig");
const Notifications = @import("ui/Notifications.zig");
const MessageActions = @import("ui/MessageActions.zig");
const Tray = @import("ui/Tray.zig");
const MessageText = @import("ui/MessageText.zig");
const Moderation = @import("ui/Moderation.zig");
const Workspace = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Transfer = struct {
    id: u64,
    kind: Kind,
    label: []u8,
    cache_key: ?[]u8 = null,
    state: State = .active,
    failure: ?Inbox.Action.Failure.Kind = null,
    failed_action: ?Inbox.Action = null,
    /// Nobody asked for it, so only the picture itself tells how it goes.
    quiet: bool = false,

    pub const Kind = enum { upload, download, thumbnail, save };
    pub const State = enum { active, done, failed, canceled };

    fn deinit(self: *Transfer) void {
        gpa.free(self.label);
        if (self.cache_key) |k| gpa.free(k);
        if (self.failed_action) |*act| act.deinit();
        self.* = undefined;
    }
};

pub const InspectedDevices = struct {
    user_id: []u8,
    devices: []DeviceEntry,

    pub const DeviceEntry = struct {
        device_id: []u8,
        display_name: ?[]u8,
        verified: bool,
        cross_signing_trusted: bool,
        blocked: bool,
        /// Blocking or unblocking did not work.
        failed: bool = false,
    };

    fn deinit(self: *InspectedDevices) void {
        gpa.free(self.user_id);
        for (self.devices) |d| {
            gpa.free(d.device_id);
            if (d.display_name) |dn| gpa.free(dn);
        }
        gpa.free(self.devices);
        self.* = undefined;
    }
};

pub const MainView = enum {
    timeline,
    home,
    space_overview,
    media_files,
    diagnostics,
    settings,
    search,
    moderation,
};

pub const RoomFilter = enum {
    all,
    unread,
    mentions,
    direct,
    encrypted,

    pub fn label(self: RoomFilter) []const u8 {
        return switch (self) {
            .all => "All",
            .unread => "Unread",
            .mentions => "Mentions",
            .direct => "Direct",
            .encrypted => "Encrypted",
        };
    }
};

pub const SideTab = enum(usize) {
    details = 0,
    members = 1,
    files = 2,
    threads = 3,
    pinned = 4,
};

pub const Action = enum {
    none,
    sign_out,
};

const RoomPage = struct { room: []u8, page: Inbox.Reader.Page };
const max_pages = 8;

pub const Draft = struct {
    buffer: ui.TextBuffer = .{},

    fn deinit(self: *Draft) void {
        self.buffer.deinit();
    }
};

pub const RoomState = struct {
    scroll_id: u64 = 0,
    loaded_limit: usize = Inbox.Reader.default_page_size,
    following: bool = true,
    anchor_body_id: u64 = 0,
    anchor_content_y: f32 = 0,
    anchor_viewport_y: f32 = 0,
    anchor_pos: ?i64 = null,
    was_overscrolling: bool = false,
    loading_older_anchor: bool = false,
    older_load_settled: bool = false,
    has_seen_messages: bool = false,
    last_seen_pos: ?i64 = null,
    unread_below_count: usize = 0,
    last_content_hash: u64 = 0,
    last_box_w: f32 = 0,
    last_window_w: f32 = 0,
    last_show_load_older: bool = false,
    /// Scrolling near the top loads more.
    more_history: bool = false,
    /// How many messages the last load found, and how many loads in a row added none.
    loaded_messages: usize = 0,
    empty_loads: u8 = 0,
    /// The oldest message in the scrolled content, as a hash of its key.
    first_row: u64 = 0,
    /// Older messages that are laid out above the content, to know their height before they go in.
    staged_rows: usize = 0,
    /// The text of the oldest message in the content, there and among the staged rows, and what each of
    /// the two is below.
    staged_ids: struct { body: u64 = 0, top: u64 = 0, old_body: u64 = 0, old_top: u64 = 0 } = .{},

    fn pinnedMinPos(self: *const RoomState) ?i64 {
        if (self.following) return null;
        const unread_pin: ?i64 = self.last_seen_pos orelse if (self.has_seen_messages) @as(i64, 0) else null;
        if (self.anchor_pos) |a| {
            if (unread_pin) |s| return @min(a, s);
            return a;
        }
        return unread_pin;
    }
};

query: ui.TextBuffer = .{},
overlay_query: ui.TextBuffer = .{},
/// The room that the arrows chose in the quick switcher, by the hash of its ID, and the text it belongs to.
overlay_room: ?u64 = null,
overlay_hash: u64 = 0,
command_query: ui.TextBuffer = .{},
invite_input: ui.TextBuffer = .{},
drafts: std.StringHashMapUnmanaged(Draft) = .empty,
room_states: std.StringHashMapUnmanaged(RoomState) = .empty,
seen_edit_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
seen_scroll_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
worker: Inbox.Worker = .{},
reader: Inbox.Reader = .{},
media_reader: Inbox.Reader = .{ .filter = .media },
selected: ?Text = null,
pending_select: ?[]u8 = null,
show_room: bool = false,
send_error: bool = false,
session_generation: u64 = 1,

// Stitch UI shell state
main_view: MainView = .timeline,
room_filter: RoomFilter = .all,
/// The Space that filters the room list. Null is Home.
space_id: ?[]u8 = null,
side_panel_open: bool = false,
side_panel_tab: SideTab = .details,
quick_switcher_open: bool = false,
command_palette_open: bool = false,
attachment_notice: bool = false,
spaces: SpaceOverview = .{},
search: Search = .{},
invites: Invites = .{},
threads: ThreadView = .{},
message_actions: MessageActions = .{},
echoes: Echoes = .{},
/// Rooms that were open before, so that they show at once again. The newest is last.
pages: std.ArrayList(RoomPage) = .empty,
/// The user sent something, so the end of the timeline comes into view.
follow_sent: bool = false,
/// The messages of the current frame, with what is on its way. In the memory of the frame.
shown_messages: []const Inbox.Message = &.{},
moderation: Moderation = .{},
media: MediaFiles = .{},
settings: Settings = .{},
notifications: Notifications = .{},
/// Over all rooms, as of the last frame.
counts: Tray.Counts = .{},
customization: design.ThemeCustomization = .{},

// Z7 media staging, decoded image cache, and transfer tracking
staged_attachment: ?ImageCache.StagedAttachment = null,
staged_count: u64 = 0,
staged_notice: ?[]u8 = null,
image_cache: ImageCache = .{},
picture_viewer: PictureViewer = .{},
avatars: Avatars = .{},
profile: Profile = .{},
transfers: std.ArrayList(Transfer) = .empty,
/// Pictures that were loaded without being asked for, by the hash of their cache key.
/// True once loaded: if the cache forgets such a picture, it may load again after it left the view.
auto_fetched: std.AutoHashMapUnmanaged(u64, bool) = .empty,
active_thread_root: ?[]u8 = null,

// Live M6/M7/M8 action state
backfill_action_id: ?u64 = null,
/// Older messages could not be fetched. They are asked for again by hand, or if another try can work,
/// after the sync with this number and this time.
history_failed: ?struct { sync: u64, until: std.Io.Timestamp } = null,
invite_action_id: ?u64 = null,
leave_action_id: ?u64 = null,
devices_action_id: ?u64 = null,
devices_target_user: ?[]u8 = null,
inspected_devices: ?InspectedDevices = null,
silent_action_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
last_receipts: std.StringHashMapUnmanaged([]u8) = .empty,
pending_receipt_room: ?[]u8 = null,
pending_receipt_event: ?[]u8 = null,
pending_receipt_since_ms: i64 = 0,
typing_sent_room: ?[]u8 = null,
typing_observed_room: ?[]u8 = null,
typing_sent_active: bool = false,
typing_last_edit_ms: i64 = 0,
typing_last_sent_ms: i64 = 0,
typing_last_hash: u64 = 0,
setup: EncryptionSetup = .{},
action_notice: ?[]u8 = null,

fn draftEntryAlloc(self: *Workspace, room_id: Text) !*Draft {
    if (self.drafts.getPtr(room_id)) |entry| return entry;
    const key = try gpa.dupe(u8, room_id);
    errdefer gpa.free(key);
    try self.drafts.put(gpa, key, .{});
    return self.drafts.getPtr(key).?;
}

fn roomStateEntryAlloc(self: *Workspace, room_id: Text) !*RoomState {
    if (self.room_states.getPtr(room_id)) |entry| return entry;
    const key = try gpa.dupe(u8, room_id);
    errdefer gpa.free(key);
    try self.room_states.put(gpa, key, .{});
    return self.room_states.getPtr(key).?;
}

/// Thread drafts live with the room drafts, so sign-out purges them alike.
fn threadDraft(self: *Workspace, room_id: Text, root: Text) !struct { draft: *Draft, key: Text } {
    var buf: [512]u8 = undefined;
    const key = try std.fmt.bufPrint(&buf, "{s}\x1f{s}", .{ room_id, root });
    const draft = try self.draftEntryAlloc(key);
    return .{ .draft = draft, .key = self.drafts.getKey(key).? };
}

pub fn draftFor(self: *Workspace, room_id: Text) ?*ui.TextBuffer {
    const entry = self.draftEntryAlloc(room_id) catch return null;
    return &entry.buffer;
}

fn purgeEditId(c: *ui.Context, id: u64) void {
    if (id == 0) return;
    if (c.focus == id) c.focus = 0;
    if (c.edits.fetchRemove(id)) |kv| {
        var undo = kv.value.undo;
        undo.deinit(c.gpa);
    }
}

fn purgeScrollId(c: *ui.Context, id: u64) void {
    if (id == 0) return;
    _ = c.scroll.remove(id);
    _ = c.scroll_max.remove(id);
    _ = c.scroll_follow.remove(id);
    _ = c.scroll_seen.remove(id);
    _ = c.overscroll.remove(id);
    if (c.scrollbar_drag) |d| {
        if (d.id == id) c.scrollbar_drag = null;
    }
}

fn trackEditId(self: *Workspace, id: u64) void {
    if (id == 0) return;
    self.seen_edit_ids.put(gpa, id, {}) catch {};
}

fn trackScrollId(self: *Workspace, id: u64) void {
    if (id == 0) return;
    self.seen_scroll_ids.put(gpa, id, {}) catch {};
}

fn setNotice(self: *Workspace, msg: Text) void {
    if (self.action_notice) |old| gpa.free(old);
    self.action_notice = gpa.dupe(u8, msg) catch null;
}

fn setStagedNotice(self: *Workspace, msg: ?Text) void {
    if (self.staged_notice) |old| gpa.free(old);
    self.staged_notice = if (msg) |m| gpa.dupe(u8, m) catch null else null;
}

pub fn setActiveThreadRoot(self: *Workspace, root_id: ?Text) void {
    if (self.active_thread_root) |old| gpa.free(old);
    self.active_thread_root = if (root_id) |id| gpa.dupe(u8, id) catch null else null;
}

pub fn clearStagedAttachment(self: *Workspace) void {
    if (self.staged_attachment) |*att| att.deinit(gpa);
    self.staged_attachment = null;
}

/// Stages a local file for sending with the composer. Headless-testable seam used by
/// the attach button, drag-and-drop handler, and tests.
pub fn stageAttachment(self: *Workspace, io: std.Io, path: Text) bool {
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    if (trimmed.len == 0) {
        self.setStagedNotice("Could not attach an empty file path.");
        return false;
    }
    const size = ImageCache.readFileSize(io, trimmed) catch {
        self.setStagedNotice("Could not read attachment file.");
        return false;
    };
    const path_copy = gpa.dupe(u8, trimmed) catch return false;
    errdefer gpa.free(path_copy);
    const name_copy = gpa.dupe(u8, std.fs.path.basename(trimmed)) catch return false;
    errdefer gpa.free(name_copy);
    const inferred = ImageCache.inferAttachment(trimmed);
    self.clearStagedAttachment();
    self.staged_attachment = .{
        .path = path_copy,
        .filename = name_copy,
        .size = size,
        .msgtype = inferred.msgtype,
        .content_type = inferred.content_type,
        .id = self.staged_count,
    };
    if (inferred.msgtype == .image) self.staged_attachment.?.loadPicture(io);
    self.countStaged();
    return true;
}

fn countStaged(self: *Workspace) void {
    self.staged_count += 1;
    self.setStagedNotice(null);
    self.attachment_notice = false;
}

/// Stages a pasted PNG, which stays in memory. Takes the bytes, of `zeroing_gpa`.
fn stagePicture(self: *Workspace, png: []u8) void {
    const refusal: ?Text = if (png.len > Media.max_fetch_bytes)
        "The pasted picture is too large."
    else if (png.len < 24 or !std.mem.eql(u8, ImageCache.contentType(png) orelse "", "image/png"))
        "The pasted picture could not be read."
    else
        null;
    if (refusal) |text| {
        session_mod.zeroing_gpa.free(png);
        return self.setStagedNotice(text);
    }
    const name = "image.png";
    const path = gpa.dupe(u8, name) catch return session_mod.zeroing_gpa.free(png);
    const filename = gpa.dupe(u8, name) catch {
        gpa.free(path);
        return session_mod.zeroing_gpa.free(png);
    };
    self.clearStagedAttachment();
    self.staged_attachment = .{
        .path = path,
        .filename = filename,
        .bytes = png,
        .size = png.len,
        .msgtype = .image,
        .content_type = "image/png",
        // From the header, as a large picture gets no preview.
        .width = std.mem.readInt(u32, png[16..20], .big),
        .height = std.mem.readInt(u32, png[20..24], .big),
        .id = self.staged_count,
    };
    self.countStaged();
}

/// Attaches what a paste without text brings: a file, or a picture.
fn takePaste(self: *Workspace, c: *ui.Context, io: std.Io) void {
    const failed = "Could not paste.";
    if (c.pasteFiles(gpa) catch return self.setStagedNotice(failed)) |paths| {
        defer nanoui.dialog.freePaths(gpa, paths);
        if (self.stageAttachment(io, paths[0]) and paths.len > 1) self.setStagedNotice("Only one file can be attached at a time. This is the first.");
    } else if (c.pasteImage(session_mod.zeroing_gpa) catch return self.setStagedNotice(failed)) |png| self.stagePicture(png);
}

fn trackTransfer(self: *Workspace, id: u64, kind: Transfer.Kind, label: Text, cache_key: ?Text) void {
    const label_copy = gpa.dupe(u8, label) catch return;
    const key_copy: ?[]u8 = if (cache_key) |k| (gpa.dupe(u8, k) catch {
        gpa.free(label_copy);
        return;
    }) else null;
    self.transfers.append(gpa, .{
        .id = id,
        .kind = kind,
        .label = label_copy,
        .cache_key = key_copy,
    }) catch {
        gpa.free(label_copy);
        if (key_copy) |k| gpa.free(k);
    };
}

fn findTransferIndex(self: *const Workspace, id: u64) ?usize {
    for (self.transfers.items, 0..) |t, i| {
        if (t.id == id) return i;
    }
    return null;
}

fn hasActiveTransferForKey(self: *const Workspace, cache_key: Text) ?u64 {
    for (self.transfers.items) |t| {
        if (t.state != .active) continue;
        if (t.cache_key) |k| {
            if (std.mem.eql(u8, k, cache_key)) return t.id;
        }
    }
    return null;
}

/// Starts fetching media bytes into the bounded in-memory image cache and tracks progress.
pub fn requestFetchMedia(self: *Workspace, source: matrix.media_events.Source, content_type: ?Text, label: Text) ?u64 {
    var key_buf: [256]u8 = undefined;
    const cache_key = ImageCache.sourceKey(&key_buf, source);
    if (cache_key) |k| {
        if (self.hasActiveTransferForKey(k)) |existing| return existing;
    }
    const id = self.worker.submit(.{ .fetch_media = .{
        .source = source,
        .content_type = content_type,
    } }) orelse {
        self.setNotice("Could not start media download.");
        return null;
    };
    self.trackTransfer(id, .download, label, cache_key);
    self.setNotice("Downloading media...");
    return id;
}

/// Loads a picture that came into view, once. One that fails waits for the button.
fn autoFetch(self: *Workspace, content: matrix.media_events.MediaContent, cache_key: Text, label: Text) void {
    if (self.worker.offline or !self.worker.ready) return;
    // What the cache would refuse is not worth it.
    const limit = ImageCache.max_entry_bytes;
    if (content.info) |info| if ((info.size orelse 0) > limit) return;
    const seen = self.auto_fetched.getOrPut(gpa, std.hash.Wyhash.hash(0, cache_key)) catch return;
    if (seen.found_existing) return;
    seen.value_ptr.* = false;
    const id = self.worker.submit(.{ .fetch_media = .{
        .source = content.source,
        .content_type = if (content.info) |info| info.mimetype else null,
        .max_bytes = limit,
    } }) orelse {
        _ = self.auto_fetched.remove(seen.key_ptr.*);
        return;
    };
    self.submitSilentAction(id);
    self.trackTransfer(id, .thumbnail, label, cache_key);
    if (self.findTransferIndex(id)) |index| self.transfers.items[index].quiet = true;
}

/// Starts saving media to `path` via `Action.Request.save_media`. Headless-testable seam.
pub fn requestSaveMedia(self: *Workspace, source: matrix.media_events.Source, path: Text, label: Text, overwrite: bool) ?u64 {
    const id = self.worker.submit(.{ .save_media = .{
        .source = source,
        .path = path,
        .overwrite = overwrite,
    } }) orelse {
        self.setNotice("Could not start media save.");
        return null;
    };
    self.trackTransfer(id, .save, label, null);
    self.setNotice("Saving media...");
    return id;
}

fn openSaveDialogAndSave(self: *Workspace, source: matrix.media_events.Source, filename: Text) void {
    const picked = nanoui.dialog.save(gpa, .{
        .title = "Save media",
        .name = filename,
    }) catch {
        self.setNotice("File save dialog unavailable.");
        return;
    };
    const path = picked orelse return;
    defer gpa.free(path);
    _ = self.requestSaveMedia(source, path, filename, true);
}

fn openAttachDialog(self: *Workspace, io: std.Io) void {
    const picked = nanoui.dialog.open(gpa, .{
        .title = "Attach file",
        .files = true,
        .multiple = false,
    }) catch {
        self.setStagedNotice("File picker unavailable on this system.");
        return;
    };
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    if (paths.len > 0) _ = self.stageAttachment(io, paths[0]);
}

/// Sends the currently staged attachment for `room`, using `caption` if non-empty.
/// Refuses cleanly without crashing when an encrypted room lacks ready crypto.
pub fn sendStagedAttachment(self: *Workspace, room: Inbox.Room, caption: ?Text) ?u64 {
    const att = self.staged_attachment orelse return null;
    if (room.encrypted) {
        const status = self.worker.crypto.getStatus();
        if (!Inbox.Crypto.enabled) {
            self.setStagedNotice("Cannot send encrypted media: build without -Dcrypto=true.");
            return null;
        }
        if (status == .locked) {
            self.setStagedNotice("Cannot send encrypted media: keyring is locked.");
            return null;
        }
        if (status != .ready) {
            self.setStagedNotice("Cannot send encrypted media: encryption store is not ready.");
            return null;
        }
    }
    const clean_caption: ?Text = if (caption) |cap| blk: {
        const trimmed = std.mem.trim(u8, cap, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else null;
    const id = self.worker.submit(.{ .send_media = .{
        .room_id = room.id,
        .path = att.path,
        .bytes = att.bytes,
        .msgtype = att.msgtype,
        .content_type = att.content_type,
        .caption = clean_caption,
        .width = att.width,
        .height = att.height,
    } }) orelse {
        self.setStagedNotice("Could not queue attachment upload.");
        return null;
    };
    self.trackTransfer(id, .upload, att.filename, null);
    self.clearStagedAttachment();
    self.setStagedNotice(null);
    return id;
}

fn setNotifyMode(self: *Workspace, room: Text, mode: Inbox.PushRules.Mode) void {
    const id = self.worker.submit(.{ .set_room_notifications = .{ .room_id = room, .mode = mode } }) orelse
        return self.setNotice("Could not change notifications.");
    self.echoes.setMode(room, mode, id);
}

fn submitSilentAction(self: *Workspace, id: ?u64) void {
    if (id) |aid| self.silent_action_ids.put(gpa, aid, {}) catch {};
}

fn clearBuffers(self: *Workspace, io: std.Io, c: ?*ui.Context) void {
    self.search.deinit();
    if (c) |ctx| MessageText.clearSelection(ctx);
    // Deinitialize readers before worker so neither reader can dereference `worker.crypto` after deinit.
    self.reader.deinit(io);
    self.media_reader.deinit(io);
    self.worker.deinit(io);
    if (c) |ctx| {
        purgeEditId(ctx, self.query.last_id);
        purgeEditId(ctx, self.overlay_query.last_id);
        purgeEditId(ctx, self.command_query.last_id);
        purgeEditId(ctx, self.invite_input.last_id);
        purgeEditId(ctx, self.profile.name.last_id);
        for (self.spaces.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        purgeEditId(ctx, self.threads.draft.last_id);
        for (self.setup.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        var seen_iter = self.seen_edit_ids.keyIterator();
        while (seen_iter.next()) |id| purgeEditId(ctx, id.*);
        var scroll_iter = self.seen_scroll_ids.keyIterator();
        while (scroll_iter.next()) |id| purgeScrollId(ctx, id.*);
    }
    self.seen_edit_ids.deinit(gpa);
    self.seen_scroll_ids.deinit(gpa);
    var rs_iter = self.room_states.iterator();
    while (rs_iter.next()) |entry| {
        if (c) |ctx| purgeScrollId(ctx, entry.value_ptr.scroll_id);
        gpa.free(entry.key_ptr.*);
    }
    self.room_states.deinit(gpa);
    var iter = self.drafts.iterator();
    while (iter.next()) |entry| {
        if (c) |ctx| purgeEditId(ctx, entry.value_ptr.buffer.last_id);
        gpa.free(entry.key_ptr.*);
        entry.value_ptr.deinit();
    }
    self.drafts.deinit(gpa);
    for (self.transfers.items) |*t| t.deinit();
    self.transfers.deinit(gpa);
    self.auto_fetched.deinit(gpa);
    self.clearStagedAttachment();
    if (self.staged_notice) |n| gpa.free(n);
    if (self.active_thread_root) |t| gpa.free(t);
    self.image_cache.deinit();
    self.picture_viewer.deinit();
    self.avatars.deinit();
    self.profile.deinit();
    self.silent_action_ids.deinit(gpa);
    var rec_iter = self.last_receipts.iterator();
    while (rec_iter.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.*);
    }
    self.last_receipts.deinit(gpa);
    if (self.pending_receipt_room) |r| gpa.free(r);
    if (self.pending_receipt_event) |e| gpa.free(e);
    if (self.typing_sent_room) |r| gpa.free(r);
    if (self.typing_observed_room) |r| gpa.free(r);
    if (self.devices_target_user) |u| gpa.free(u);
    if (self.inspected_devices) |*devs| devs.deinit();
    if (self.pending_select) |id| gpa.free(id);
    if (self.selected) |id| gpa.free(id);
    if (self.space_id) |id| gpa.free(id);
    if (self.action_notice) |n| gpa.free(n);
    self.query.deinit();
    self.overlay_query.deinit();
    self.command_query.deinit();
    self.invite_input.deinit();
    self.spaces.deinit();
    self.invites.deinit();
    self.threads.deinit(gpa);
    self.message_actions.deinit();
    self.setup.deinit();
    self.echoes.deinit();
    for (self.pages.items) |*p| {
        gpa.free(p.room);
        p.page.deinit();
    }
    self.pages.deinit(gpa);
    self.moderation.deinit();
}

/// Resets workspace state for a new session, purging NanoUI composer undo history and
/// advancing the composer session generation so old edits cannot leak across sign-out.
pub fn resetSession(self: *Workspace, io: std.Io, c: ?*ui.Context) void {
    const next_gen = self.session_generation + 1;
    const saved_cust = self.customization;
    const choices = self.settings.choices();
    // NanoUI outlives the session too, and keeps pictures by key.
    const staged = self.staged_count;
    self.clearBuffers(io, c);
    // Outlives the session, so that its notifications can still be closed.
    self.notifications.signOut(io);
    const kept = self.notifications;
    self.* = .{
        .session_generation = next_gen,
        .customization = saved_cust,
        .staged_count = staged,
        .notifications = kept,
    };
    // They belong to the user of this computer, not to the account.
    self.settings.choose(choices);
}

pub fn deinit(self: *Workspace, io: std.Io) void {
    self.notifications.deinit(io);
    self.clearBuffers(io, null);
    self.* = .{};
}

fn keepPage(self: *Workspace) void {
    const room = self.selected orelse return;
    self.pages.ensureUnusedCapacity(gpa, 1) catch return;
    const copy = gpa.dupe(u8, room) catch return;
    const page = self.reader.takePage() orelse return gpa.free(copy);
    self.pages.appendAssumeCapacity(.{ .room = copy, .page = page });
    if (self.pages.items.len <= max_pages) return;
    var oldest = self.pages.orderedRemove(0);
    gpa.free(oldest.room);
    oldest.page.deinit();
}

fn select(self: *Workspace, c: *ui.Context, io: std.Io, id: ?Text) void {
    const next = if (id) |key| gpa.dupe(u8, key) catch {
        self.reader.failed = true;
        return;
    } else null;
    MessageText.clearSelection(c);
    // It was meant for the room it was attached in.
    if (!std.mem.eql(u8, self.selected orelse "", id orelse "")) {
        self.clearStagedAttachment();
        self.setStagedNotice(null);
    }
    self.keepPage();
    self.reader.deinit(io);
    self.echoes.roomChanged();
    self.media_reader.deinit(io);
    self.media_reader.filter = .media;
    if (self.selected) |old| gpa.free(old);
    self.selected = next;
    if (next) |key| {
        if (self.room_states.getPtr(key)) |rs| {
            self.reader.setLimit(rs.loaded_limit);
            self.reader.setPinnedMinPos(rs.pinnedMinPos());
        }
        for (self.pages.items, 0..) |p, index| if (std.mem.eql(u8, p.room, key)) {
            self.reader.putPage(p.page);
            gpa.free(p.room);
            _ = self.pages.orderedRemove(index);
            break;
        };
    }
    self.reader.dirty = next != null;
    self.media_reader.dirty = next != null;
    if (self.typing_sent_active) {
        if (self.typing_sent_room) |old_room| {
            self.submitSilentAction(self.worker.setTyping(old_room, false));
            gpa.free(old_room);
            self.typing_sent_room = null;
        }
        self.typing_sent_active = false;
        self.typing_last_hash = 0;
    }
    if (self.pending_receipt_room) |r| {
        gpa.free(r);
        self.pending_receipt_room = null;
    }
    if (self.pending_receipt_event) |e| {
        gpa.free(e);
        self.pending_receipt_event = null;
    }
    if (self.typing_observed_room) |old| {
        gpa.free(old);
        self.typing_observed_room = null;
    }
    self.backfill_action_id = null;
    self.history_failed = null;
    self.invite_action_id = null;
    self.invite_input.set("");
    self.leave_action_id = null;
    self.devices_action_id = null;
    if (self.devices_target_user) |u| gpa.free(u);
    self.devices_target_user = null;
    if (self.inspected_devices) |*devs| devs.deinit();
    self.inspected_devices = null;
    self.send_error = false;
    self.attachment_notice = false;
    self.setStagedNotice(null);
    self.setActiveThreadRoot(null);
    self.message_actions.roomChanged();
    self.moderation.roomChanged();
}

/// Filters the room list to a Space, or to nothing for Home. A listing in flight is forgotten.
fn selectSpace(self: *Workspace, id: ?Text) void {
    const next = if (id) |key| gpa.dupe(u8, key) catch return else null;
    if (self.space_id) |old| gpa.free(old);
    self.space_id = next;
    self.spaces.leave();
}

fn findSpace(spaces: []const Inbox.Space, id: ?Text) ?Inbox.Space {
    const key = id orelse return null;
    for (spaces) |space| if (std.mem.eql(u8, space.id, key)) return space;
    return null;
}

/// The first letters of the first two words.
fn monogram(c: *ui.Context, title: Text) Text {
    var words = std.mem.tokenizeAny(u8, design.clip(title), " ");
    const first = initial(words.next() orelse return "#");
    return c.print("{s}{s}", .{ first, if (words.next()) |word| initial(word) else "" });
}

fn messageKey(buf: *[64]u8, m: Inbox.Message, idx: usize) Text {
    if (m.transaction_id) |txn_id| return txn_id;
    if (m.event_id) |eid| return eid;
    return std.fmt.bufPrint(buf, "msg:{d}", .{idx}) catch "msg";
}

/// How far below the box `top` the box `id` is in the last frame.
fn distance(c: *const ui.Context, top: u64, id: u64) f32 {
    return (c.rects.get(id) orelse return 0).y - (c.rects.get(top) orelse return 0).y;
}

fn rowHash(m: Inbox.Message, idx: usize) u64 {
    var buf: [64]u8 = undefined;
    return std.hash.Wyhash.hash(0, messageKey(&buf, m, idx));
}

fn hashMessages(messages: []const Inbox.Message) u64 {
    var hasher = std.hash.Wyhash.init(messages.len);
    for (messages) |m| {
        if (m.event_id) |eid| hasher.update(eid);
        if (m.transaction_id) |txn| hasher.update(txn);
        hasher.update(m.sender);
        hasher.update(&.{0});
        hasher.update(m.body);
        hasher.update(&.{@backingInt(m.delivery)});
    }
    return hasher.final();
}

fn renderSectionDivider(c: *ui.Context, key_str: Text, label: Text, emphasized: bool, mention_color: ui.Color) void {
    ui.key(c, key_str);
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10).py(12);
    defer bar.end();
    ui.div(c).grow().h(1).bg(if (emphasized) mention_color else c.theme.border).end();
    ui.text(c, label, .{
        .size = 11,
        .weight = if (emphasized) .semibold else .medium,
        .color = if (emphasized) mention_color else c.theme.muted,
    });
    ui.div(c).grow().h(1).bg(if (emphasized) mention_color else c.theme.border).end();
}

fn queueSelect(self: *Workspace, id: Text) void {
    const copy = gpa.dupe(u8, id) catch return;
    if (self.pending_select) |old| gpa.free(old);
    self.pending_select = copy;
}

/// Returns the vertical scroll offset that produced the current `c.rects` entries,
/// accounting for NanoUI's retained wheel fast path (`c.retain.scroll_offsets`) and overscroll.
fn rectScrollOffset(c: *const ui.Context, id: u64) f32 {
    var retained_y: ?f32 = null;
    for (c.retain.scroll_offsets.items) |saved| {
        if (saved.id == id) {
            retained_y = saved.y;
            break;
        }
    }
    const base = retained_y orelse c.scroll_seen.get(id) orelse ui.scrollOffset(c, id, .y);
    return base + (c.overscroll.get(id) orelse 0);
}

/// Ensures retained wheel scroll frames cannot leave the "Jump to latest" bar stale when
/// crossing the end-of-timeline boundary in an otherwise idle room.
pub fn afterFrame(self: *Workspace, c: *ui.Context) void {
    if (self.main_view != .timeline) return;
    const id = self.selected orelse return;
    const rs = self.room_states.getPtr(id) orelse return;
    if (rs.scroll_id == 0) return;
    const max_s = ui.scrollMax(c, rs.scroll_id);
    if (max_s <= 0) return;
    const at_end_now = ui.scrollAtEnd(c, rs.scroll_id);
    if (c.stats.retained) {
        if (at_end_now != rs.following or (rs.more_history and ui.scrollOffset(c, rs.scroll_id, .y) < history_lead)) {
            c.retain.scroll_scene_ok = false;
            c.frameIn(0);
        }
    } else if (rs.following or ui.scrollOffset(c, rs.scroll_id, .y) >= max_s - 120) {
        // Near or at the end, the next wheel notch can cross the Jump-to-latest threshold;
        // build directly on that scroll event instead of serving a stale retained scene.
        c.retain.scroll_scene_ok = false;
    }
}

/// How far from the top, in points, older messages start to load.
const history_lead = 900;

/// Events such as state changes show nothing. After this many loads in a row without a message, the
/// next one needs a click, or a room full of them would load all its history at once.
const max_empty_loads = 5;
/// If the server does not say when to ask it again.
const history_retry_ms = 30_000;

/// Loads the messages before the shown ones, from the cache first and then from the server.
fn loadHistory(self: *Workspace, c: *ui.Context, rs: *RoomState, room_id: Text) void {
    if (!self.reader.loadOlder()) {
        if (!self.reader.has_server_gap or self.backfill_action_id != null) return;
        self.history_failed = null;
        self.backfill_action_id = self.worker.backfillRoom(room_id) orelse return;
        // The top of the timeline tells how it goes.
        self.submitSilentAction(self.backfill_action_id);
    }
    // At the end, the newest message stays in view instead.
    if (!rs.following) {
        rs.loading_older_anchor = true;
        rs.older_load_settled = false;
    }
    c.changed = true;
}

fn viewTimeline(self: *Workspace, c: *ui.Context, io: std.Io, room: Inbox.Room, messages: []const Inbox.Message, allow_load_older: bool, current_user: ?Text) void {
    const sys = design.presets[0].withCustomization(self.customization);
    const mention_color = if (c.theme.dark) ui.Color.hex(0xe05252) else ui.Color.hex(0xd14343);
    // While switching rooms, doing an initial load, or recovering from a failed initial read,
    // keep the placeholder outside the room's `scrollBox` so NanoUI never clamps the room's
    // saved scroll offset to 0 or wipes its unread watermark.
    // A room that is known to miss history stays, or each sync would take its link away.
    const is_reading = (self.reader.job != null or self.reader.dirty) and !self.reader.has_server_gap;
    // Before the first read, a text on its way does not count as the content of the room.
    const nothing_read = messages.len == 0 or (self.reader.finished == 0 and self.reader.messages.items.len == 0);
    if (allow_load_older and nothing_read and (is_reading or self.reader.failed)) {
        const loading = ui.div(c).column().wFull().grow().p(22);
        if (!self.reader.failed) {
            ui.text(c, "Loading messages…", .{ .color = c.theme.muted });
        }
        loading.end();
        return;
    }

    var fallback_state: RoomState = .{};
    const rs: *RoomState = self.roomStateEntryAlloc(room.id) catch &fallback_state;

    const scroll_key = c.print("timeline:{d}:{s}", .{ self.session_generation, room.id });
    const scroll_id = ui.scrollBox(c, .{
        .width = .fill,
        .grow = 1,
        .follow_end = true,
        .padding = .all(if (c.size.w < design.space.compact_breakpoint) 14 else 20),
        .gap = 0,
    }, scroll_key);
    rs.scroll_id = scroll_id;
    self.trackScrollId(scroll_id);

    const prev_box_rect = c.rects.get(scroll_id);
    const prev_scroll = ui.scrollOffset(c, scroll_id, .y);
    const prev_max = ui.scrollMax(c, scroll_id);
    const at_end_geom = ui.scrollAtEnd(c, scroll_id);
    const rect_scroll = rectScrollOffset(c, scroll_id);
    const dragging_thumb = if (c.scrollbar_drag) |d| d.id == scroll_id else false;
    const overscrolling = @abs(c.overscroll.get(scroll_id) orelse 0) > 0.05;
    const box_w: f32 = if (prev_box_rect) |r| r.w else 0;
    const win_w: f32 = c.size.w;
    const width_changed = (box_w > 0 and rs.last_box_w > 0 and @abs(box_w - rs.last_box_w) > 0.5) or
        (win_w > 0 and rs.last_window_w > 0 and @abs(win_w - rs.last_window_w) > 0.5);

    if (!self.reader.loading_older and !self.reader.failed and rs.loaded_limit != self.reader.limit and allow_load_older) {
        rs.loaded_limit = self.reader.limit;
    }
    if (self.reader.failed and !self.reader.loading_older) {
        rs.loading_older_anchor = false;
        rs.older_load_settled = false;
    }

    // While actively scrubbing the scrollbar or rubber-banding, discard the old anchor so we
    // recapture cleanly from the user's final position without applying a stale pre-gesture delta.
    const settling_overscroll = !overscrolling and rs.was_overscrolling;
    if (dragging_thumb or overscrolling) {
        rs.anchor_body_id = 0;
    }
    rs.was_overscrolling = overscrolling;
    if (settling_overscroll) {
        rs.anchor_body_id = 0;
        c.frameIn(0);
    }

    // Run anchor compensation BEFORE considering `rs.following = true`, so a layout clamp
    // (e.g. widening the window and shortening wrapped messages above the viewport) pulls the
    // offset back to the anchored message instead of erasing the anchor and unread boundary.
    // Preserve any user wheel delta (`prev_scroll - scroll_seen`) that arrived after the last
    // full layout so anchor compensation never undoes concurrent wheel input.
    var adjusted = false;
    if (rs.anchor_body_id != 0 and prev_box_rect != null and (!rs.following or rs.loading_older_anchor) and !dragging_thumb and !overscrolling and !settling_overscroll) {
        if (c.rects.get(rs.anchor_body_id)) |anchor_rect| {
            const new_content_y = (anchor_rect.y - prev_box_rect.?.y) + rect_scroll;
            const delta = new_content_y - rs.anchor_content_y;
            if (@abs(delta) > 0.5) {
                const layout_scroll = c.scroll_seen.get(scroll_id) orelse prev_scroll;
                const user_wheel_delta = prev_scroll - layout_scroll;
                const desired_scroll = @max(0, new_content_y - rs.anchor_viewport_y + user_wheel_delta);
                if (@abs(desired_scroll - prev_scroll) > 0.5) {
                    ui.setScrollOffset(c, scroll_id, .y, desired_scroll);
                    c.scroll_follow.put(c.gpa, scroll_id, false) catch {};
                    adjusted = true;
                    c.frameIn(0);
                }
                rs.anchor_content_y = new_content_y;
                rs.anchor_viewport_y = new_content_y - desired_scroll;
            }
        }
    }

    // Keep explicit follow intent synchronized with NanoUI's `scroll_follow`.
    if (adjusted or (prev_max > 0 and !at_end_geom)) {
        rs.following = false;
    } else if (at_end_geom and !rs.loading_older_anchor) {
        if (rs.following or !width_changed) {
            rs.following = true;
            c.scroll_follow.put(c.gpa, scroll_id, true) catch {};
        }
    }
    if (self.follow_sent) {
        self.follow_sent = false;
        ui.scrollToEnd(c, scroll_id);
        c.scroll_follow.put(c.gpa, scroll_id, true) catch {};
        rs.following = true;
        rs.anchor_body_id = 0;
        rs.anchor_pos = null;
    }
    const at_end = rs.following;

    // Always complete `loading_older_anchor` after one post-load layout pass (even on 0-delta or missing anchor).
    if (rs.loading_older_anchor and !self.reader.loading_older) {
        if (rs.older_load_settled or adjusted) {
            rs.loading_older_anchor = false;
            rs.older_load_settled = false;
        } else {
            rs.older_load_settled = true;
            c.frameIn(0);
        }
    }

    const content_hash = hashMessages(messages);
    // Older messages, and a copy of the message below them, are first laid out where nobody sees them, as
    // their height is not known yet. One frame later they are in the content, whose scroll position moves
    // with them.
    const fresh: usize = if (at_end or dragging_thumb or prev_box_rect == null or rs.first_row == 0) 0 else for (messages, 0..) |m, index| {
        if (rowHash(m, index) == rs.first_row) break index;
    } else 0;
    var staging = false;
    if (fresh > 0) {
        if (rs.staged_rows == fresh) {
            // Without a text to compare, the anchor below does it, one frame late.
            const known = rs.staged_ids.body != 0 and rs.staged_ids.old_body != 0;
            const ids: @TypeOf(rs.staged_ids) = if (known) rs.staged_ids else .{};
            // Under other messages, the oldest one can lose its header and the date above it.
            const by = distance(c, ids.top, ids.body) - distance(c, ids.old_top, ids.old_body);
            const moved = @max(0, ui.scrollOffset(c, scroll_id, .y) + by);
            ui.setScrollOffset(c, scroll_id, .y, moved);
            // Not a move of the user, which could end up following the newest message.
            c.scroll_seen.put(c.gpa, scroll_id, moved) catch {};
            c.scroll_follow.put(c.gpa, scroll_id, false) catch {};
        } else staging = true;
        c.frameIn(0);
    }
    rs.staged_rows = if (staging) fresh else 0;
    if (!staging) rs.first_row = if (messages.len > 0) rowHash(messages[0], 0) else 0;

    const show_load_older = allow_load_older and (self.reader.has_older or self.reader.loading_older);
    const has_server_gap = allow_load_older and self.reader.has_server_gap;
    const show_history_start = allow_load_older and !show_load_older and
        (has_server_gap or (rs.loaded_limit > Inbox.Reader.default_page_size and messages.len > 0));
    const can_ask = !self.worker.offline and if (self.history_failed) |failed|
        failed.sync < self.worker.syncs and failed.until.nanoseconds <= std.Io.Timestamp.now(io, .awake).nanoseconds
    else
        true;
    rs.more_history = allow_load_older and !self.reader.failed and rs.empty_loads < max_empty_loads and
        (self.reader.has_older or (has_server_gap and can_ask));
    const idle = self.reader.job == null and !self.reader.dirty and self.backfill_action_id == null and !self.search.isJumping();
    if (rs.more_history and idle and prev_box_rect != null and prev_scroll < history_lead and !dragging_thumb and !overscrolling and !settling_overscroll) {
        // The message to keep in place is known one frame after scrolling away from the end, and what the
        // last load brought has to be in its place before the distance to the top counts.
        if (content_hash != rs.last_content_hash or adjusted or fresh > 0 or rs.loading_older_anchor or !(at_end or rs.anchor_body_id != 0)) {
            c.frameIn(0);
        } else {
            rs.empty_loads = if (messages.len > rs.loaded_messages) 0 else rs.empty_loads + 1;
            rs.loaded_messages = messages.len;
            self.loadHistory(c, rs, room.id);
        }
    }
    if (rs.anchor_body_id != 0 and (!at_end or rs.loading_older_anchor) and !dragging_thumb) {
        if (content_hash != rs.last_content_hash or width_changed or show_load_older != rs.last_show_load_older) {
            c.frameIn(0);
        }
    }
    rs.last_content_hash = content_hash;
    rs.last_box_w = box_w;
    rs.last_window_w = win_w;
    rs.last_show_load_older = show_load_older;

    // Unread tracking by monotonic synced SQLite `position` (zero allocations, survives reconciliation
    // and window eviction, and never counts local outbox echoes or the user's own sends as unread).
    var unread_boundary_idx: ?usize = null;
    var latest_synced_pos: ?i64 = null;
    for (messages) |m| {
        if (m.delivery == .synced) {
            if (m.position) |pos| {
                if (latest_synced_pos == null or pos > latest_synced_pos.?) latest_synced_pos = pos;
            }
        }
    }
    if (messages.len == 0) {
        if (!allow_load_older or (!self.reader.dirty and self.reader.job == null and !self.reader.failed)) {
            rs.has_seen_messages = false;
            rs.unread_below_count = 0;
            rs.last_seen_pos = null;
        }
    } else if (!rs.has_seen_messages or (at_end and !rs.loading_older_anchor)) {
        rs.has_seen_messages = true;
        rs.unread_below_count = 0;
        if (latest_synced_pos) |pos| rs.last_seen_pos = pos;
    } else {
        // When a room previously held only local outbox echoes (`last_seen_pos == null`), treat
        // every subsequent synced remote message as new until the user returns to the end.
        const seen_pos: i64 = rs.last_seen_pos orelse std.math.minInt(i64);
        var new_synced: usize = 0;
        var first_new: ?usize = null;
        for (messages, 0..) |m, idx| {
            if (m.delivery != .synced) continue;
            const pos = m.position orelse continue;
            if (pos <= seen_pos) continue;
            if (current_user) |me| {
                if (std.mem.eql(u8, m.sender, me)) continue;
            }
            if (first_new == null) first_new = idx;
            new_synced += 1;
        }
        unread_boundary_idx = first_new;
        rs.unread_below_count = new_synced;
    }

    if (show_load_older) {
        ui.key(c, "load-older");
        const top_bar = ui.div(c).row().wFull().h(36).itemsCenter().justifyCenter().pb(6);
        if (self.reader.loading_older) {
            ui.text(c, "Loading older messages…", .{ .size = 13, .color = c.theme.muted });
        } else if (design.link(c, "Load older messages")) {
            rs.empty_loads = 0;
            self.loadHistory(c, rs, room.id);
        }
        top_bar.end();
    } else if (show_history_start) {
        // Reserve the same 36pt slot at the top once pagination reaches the beginning of cached history
        // so non-renderable final pages never shift message bodies upward even at scroll offset 0.
        ui.key(c, "load-older");
        const top_bar = ui.div(c).row().wFull().h(36).itemsCenter().justifyCenter().pb(6);
        if (has_server_gap) {
            if (self.backfill_action_id != null) {
                ui.text(c, "Loading earlier messages…", .{ .size = 13, .color = c.theme.muted });
            } else if (design.link(c, "Load earlier messages")) {
                rs.empty_loads = 0;
                self.loadHistory(c, rs, room.id);
            }
        } else {
            ui.text(c, "Beginning of cached history", .{ .size = 12, .color = c.theme.muted });
        }
        top_bar.end();
    }

    if (messages.len == 0 and !self.reader.failed) {
        OnboardingEmpty.noMessages(c, sys, room.title, room.encrypted, has_server_gap);
    }

    var next_anchor_id: u64 = 0;
    var next_anchor_content_y: f32 = 0;
    var next_anchor_viewport_y: f32 = 0;
    var next_anchor_pos: ?i64 = null;
    const msg_gap = self.customization.density.messageGap();
    const grp_gap = self.customization.density.groupGap();
    const body_size = sys.scaleFont(14);
    var prev_visible_idx: ?usize = null;
    const staged_box = if (staging) blk: {
        ui.key(c, "older-rows");
        const box = ui.div(c).absolute().offset(0, -1_000_000).column().wFull();
        rs.staged_ids = .{ .top = c.node(box.index).id };
        break :blk box;
    } else null;
    for (0..messages.len + @intFromBool(staging)) |step| {
        const in_stage = staging and step <= fresh;
        const idx = if (staging and !in_stage) step - 1 else step;
        const m = messages[idx];
        if (staging and step == fresh + 1) {
            staged_box.?.end();
            ui.key(c, "content-rows");
            const top = ui.div(c).wFull().h(0);
            rs.staged_ids.old_top = c.node(top.index).id;
            top.end();
            prev_visible_idx = null;
        }
        // Hide thread replies from the main timeline when their root is in the loaded window;
        // clicking the root's thread pill opens them in the contextual Threads panel.
        if (m.thread_root_id) |root_id| {
            var has_root = false;
            for (messages) |cand| {
                if (cand.event_id) |ceid| {
                    if (std.mem.eql(u8, ceid, root_id)) {
                        has_root = true;
                        break;
                    }
                }
            }
            if (has_root) continue;
        }

        var key_buf: [64]u8 = undefined;
        const row_key = messageKey(&key_buf, m, idx);
        const date_changed = blk: {
            const ts = m.timestamp_ms orelse break :blk false;
            const prev_i = prev_visible_idx orelse break :blk true;
            const prev_ts = messages[prev_i].timestamp_ms orelse break :blk m.delivery == .synced;
            break :blk sys.chat.clock.day(ts) != sys.chat.clock.day(prev_ts);
        };
        if (date_changed) {
            const day = sys.chat.clock.day(m.timestamp_ms.?);
            const label = sys.chat.clock.date(c, day);
            // Key each date divider by the first message in its run so recurring days
            // (out-of-order origin timestamps) never collide in NanoUI's ID map.
            renderSectionDivider(c, c.print("date:{d}:{s}", .{ day, row_key }), label, false, mention_color);
        }

        const is_unread_boundary = unread_boundary_idx != null and unread_boundary_idx.? == idx;
        if (is_unread_boundary) {
            renderSectionDivider(c, "unread-boundary", "New messages", true, mention_color);
        }

        const grouped = blk: {
            if (date_changed or is_unread_boundary or !sys.chat.grouped) break :blk false;
            const prev_i = prev_visible_idx orelse break :blk false;
            const prev = messages[prev_i];
            // A row that shows how its delivery went has its own header.
            for ([_]Inbox.Delivery{ prev.delivery, m.delivery }) |d| if (d == .failed or d == .queued_offline) break :blk false;
            if (!std.mem.eql(u8, prev.sender, m.sender)) break :blk false;
            const prev_ts = prev.timestamp_ms orelse break :blk false;
            const curr_ts = m.timestamp_ms orelse break :blk false;
            break :blk curr_ts >= prev_ts and (curr_ts - prev_ts) <= Inbox.group_window_ms;
        };

        const is_first_visible = prev_visible_idx == null;
        prev_visible_idx = idx;

        ui.key(c, row_key);
        const top_pad: f32 = if (is_first_visible or date_changed or is_unread_boundary) 0 else if (grouped) grp_gap else msg_gap;
        var item = ui.div(c).column().wFull().pt(top_pad);
        if (self.search.isTarget(m.event_id)) item = item.bg(c.theme.surface_hover);
        const row = ui.div(c).row().wFull().gap(12);
        var body_id: u64 = 0;
        if (!grouped) {
            if (sys.chat.avatars) {
                const avatar = ui.div(c).size(34, 34).rounded(sys.radius).bg(c.theme.surface_hover).border(c.theme.border).borderW(1).center().control();
                const hit = c.interact(avatar.index, .{});
                self.avatars.view(c, avatar, m.sender, initial(m.sender), 34, sys.radius, 12);
                avatar.end();
                if (hit.clicked) self.moderation.open(c, m.sender);
            }
            const block = ui.div(c).column().grow().gap(4);
            const meta = ui.div(c).row().wFull().itemsCenter().gap(8);
            ui.key(c, "sender");
            const sender = ui.div(c).row().control();
            const sender_hit = c.interact(sender.index, .{});
            c.addA11y(sender.index, .button, m.sender, "", false, true);
            ui.text(c, m.sender, .{ .size = sys.scaleFont(13), .weight = .semibold, .truncate = .ellipsis });
            sender.end();
            if (sender_hit.clicked) self.moderation.open(c, m.sender);
            const status_label = switch (m.delivery) {
                .synced => sys.chat.clock.time(c, m),
                .pending => "Sending…",
                .queued_offline => "Queued offline",
                .sent => "Sent",
                .failed => "Failed to send",
            };
            ui.text(c, status_label, .{ .size = 11, .color = if (m.delivery == .failed) mention_color else c.theme.muted });
            if (m.edited and !m.redacted) {
                ui.text(c, "(edited)", .{ .size = 11, .color = c.theme.muted });
            }
            if (m.encrypted and m.decrypted and m.trust_state != .verified and m.trust_state != .none) {
                const trust_lbl = switch (m.trust_state) {
                    .identity_changed => "Identity changed",
                    .mismatched_sender => "Mismatched sender",
                    .unauthenticated_key => "Backup key",
                    else => "Unverified",
                };
                design.statusChip(c, sys, trust_lbl, if (m.trust_state == .identity_changed or m.trust_state == .mismatched_sender) .danger else .warning);
            } else if (m.encrypted and !m.decrypted and m.decrypt_error != null) {
                design.statusChip(c, sys, "Unable to decrypt", .warning);
            }
            if (m.delivery == .failed) {
                if (m.transaction_id) |txn_id| {
                    ui.key(c, txn_id);
                    if (!self.message_actions.failedMessage(c, m) and design.link(c, "Dismiss")) {
                        if (self.worker.dismissOutbox(txn_id)) c.changed = true;
                    }
                }
            }
            meta.end();
            ui.key(c, "body");
            const body_wrap = ui.div(c).column().wFull().gap(4);
            body_id = body_wrap.c.node(body_wrap.index).id;
            self.renderMessageContent(c, sys, io, room.id, m, body_size, false);
            body_wrap.end();
            block.end();
        } else {
            if (sys.chat.avatars) ui.div(c).w(34).h(1).end();
            const block = ui.div(c).column().grow();
            ui.key(c, "body");
            const body_wrap = ui.div(c).column().wFull().gap(4);
            body_id = body_wrap.c.node(body_wrap.index).id;
            self.renderMessageContent(c, sys, io, room.id, m, body_size, true);
            body_wrap.end();
            block.end();
        }
        if (staging and idx == fresh) (if (in_stage) &rs.staged_ids.body else &rs.staged_ids.old_body).* = body_id;
        self.message_actions.trigger(c, m);
        self.message_actions.hover(c, sys, row, m, if (prev_box_rect) |r| r.y else null);
        row.end();
        item.end();

        // Rows have a position one frame after they first appear.
        if (self.search.wantsScroll(m.event_id)) {
            if (prev_box_rect != null and c.rects.get(body_id) != null) {
                const content_y = (c.rects.get(body_id).?.y - prev_box_rect.?.y) + rect_scroll;
                ui.setScrollOffset(c, scroll_id, .y, @max(0, content_y - 60));
                c.scroll_follow.put(c.gpa, scroll_id, false) catch {};
                rs.following = false;
                rs.anchor_body_id = 0;
                rs.anchor_pos = m.position;
                adjusted = true;
                self.search.jump.?.done = true;
            }
            c.frameIn(0);
        }

        if (!adjusted and next_anchor_id == 0 and prev_box_rect != null and (!at_end or rs.loading_older_anchor)) {
            if (c.rects.get(body_id)) |br| {
                if (br.y + br.h > prev_box_rect.?.y) {
                    next_anchor_id = body_id;
                    next_anchor_content_y = (br.y - prev_box_rect.?.y) + rect_scroll;
                    // Pair viewport Y with `prev_scroll` (not `rect_scroll`) so a wheel scroll
                    // arriving on the same frame as a height change is preserved by compensation.
                    next_anchor_viewport_y = next_anchor_content_y - prev_scroll;
                    next_anchor_pos = m.position;
                }
            }
        }
    }
    ui.end(c);

    if (at_end and !rs.loading_older_anchor) {
        rs.anchor_body_id = 0;
        rs.anchor_pos = null;
    } else if (!adjusted and !dragging_thumb and !overscrolling and !settling_overscroll and next_anchor_id != 0) {
        rs.anchor_body_id = next_anchor_id;
        rs.anchor_content_y = next_anchor_content_y;
        rs.anchor_viewport_y = next_anchor_viewport_y;
        if (next_anchor_pos) |pos| rs.anchor_pos = pos;
    } else if (rs.anchor_body_id == 0 and prev_max > 0 and !at_end) {
        // Schedule one immediate frame so a fresh scroll-up transition captures its reading anchor.
        c.frameIn(0);
    }

    if (!at_end and prev_max > 0) {
        const jump_bar = ui.div(c).row().wFull().center().px(18).py(6).bg(c.theme.surface);
        const jump_label = if (rs.unread_below_count > 0)
            c.print("Jump to latest ({d} new)", .{rs.unread_below_count})
        else
            "Jump to latest";
        if (ui.button(c, jump_label, .{ .size = 12, .focusable = true }).clicked) {
            ui.scrollToEnd(c, scroll_id);
            c.scroll_follow.put(c.gpa, scroll_id, true) catch {};
            rs.following = true;
            rs.anchor_body_id = 0;
            rs.anchor_pos = null;
            rs.loading_older_anchor = false;
            rs.older_load_settled = false;
            rs.unread_below_count = 0;
            if (latest_synced_pos) |pos| rs.last_seen_pos = pos;
            c.changed = true;
        }
        jump_bar.end();
    }

    if (allow_load_older) {
        self.reader.setPinnedMinPos(rs.pinnedMinPos());
    }
}

pub fn initial(name: Text) Text {
    if (name.len == 0) return "#";
    const start: usize = if (name.len > 1 and name[0] == '@') 1 else 0;
    const len = std.unicode.utf8ByteSequenceLength(name[start]) catch return "#";
    return name[start..@min(name.len, start + len)];
}

fn isDirectRoom(room: Inbox.Room) bool {
    return room.title.len > 0 and (room.title[0] == '@' or std.mem.eql(u8, room.id, "m"));
}

fn matchesFilter(room: Inbox.Room, filter: RoomFilter, search: Text) bool {
    if (search.len > 0 and std.ascii.findIgnoreCase(room.title, search) == null) return false;
    return switch (filter) {
        .all => true,
        .unread => room.notification_count > 0 or room.highlight_count > 0,
        .mentions => room.highlight_count > 0,
        .direct => isDirectRoom(room),
        .encrypted => room.encrypted,
    };
}

fn applyDraftAcknowledgements(self: *Workspace) bool {
    var any = false;
    var completed = self.worker.takeCompletedCommands();
    defer Inbox.Worker.freeCommandList(&completed);
    // From the newest, as each text goes before the others in the draft.
    var index = completed.items.len;
    while (index > 0) {
        index -= 1;
        if (completed.items[index] != .enqueue) continue;
        const e = completed.items[index].enqueue;
        if (!any) self.send_error = false;
        any = true;
        if (e.status == .acked) {
            self.echoes.stored(e.request_id, self.selected, self.reader.started + 1);
        } else if (self.echoes.refused(e.request_id)) |text| self.restoreText(text);
    }
    // Also without a receipt, which an allocation can prevent.
    if (self.worker.storage_failed) while (self.echoes.refused(null)) |text| {
        self.restoreText(text);
        any = true;
    };
    return any;
}

/// A text that could not be stored goes back into the draft, before what was typed since.
fn restoreText(self: *Workspace, text: Echoes.Refused) void {
    defer {
        gpa.free(text.room);
        gpa.free(text.body);
    }
    self.send_error = true;
    const draft = self.draftEntryAlloc(text.room) catch return;
    const typed = draft.buffer.text();
    if (typed.len == 0) return draft.buffer.set(text.body);
    const both = std.mem.concat(gpa, u8, &.{ text.body, "\n", typed }) catch return;
    defer gpa.free(both);
    draft.buffer.set(both);
}

fn applyCompletedActions(self: *Workspace, io: std.Io) bool {
    var any = false;
    var actions = self.worker.takeCompletedActions();
    var idx: usize = 0;
    while (idx < actions.items.len) {
        var act = actions.items[idx];
        const outcome = act.outcome orelse {
            act.deinit();
            idx += 1;
            continue;
        };
        // Nothing that the timeline would have to be read again for.
        if (self.avatars.complete(&act)) {
            idx += 1;
            continue;
        }
        if (self.moderation.complete(&act) or self.profile.complete(&self.worker, &act)) {
            any = true;
            idx += 1;
            continue;
        }
        if (act.request == .send_relation or act.request == .redact_event) {
            if (!self.message_actions.complete(io, &self.worker, act)) act.deinit();
            self.reader.dirty = true;
            any = true;
            idx += 1;
            continue;
        }
        switch (self.setup.complete(&act)) {
            .ignored => {},
            else => |effect| {
                if (effect == .keys_imported) {
                    self.reader.dirty = true;
                    self.media_reader.dirty = true;
                }
                any = true;
                act.deinit();
                idx += 1;
                continue;
            },
        }
        if (outcome == .failed) self.echoes.failed(act.id) else if (act.request == .set_read_markers) {
            self.echoes.readStored(act.request.set_read_markers.room_id, self.worker.syncs);
        }
        const is_silent = self.silent_action_ids.remove(act.id);
        if (self.backfill_action_id != null and self.backfill_action_id.? == act.id) {
            self.backfill_action_id = null;
            if (outcome == .failed) self.history_failed = .{
                .sync = if (outcome.failed.retryable) self.worker.syncs else std.math.maxInt(u64),
                .until = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(@intCast(@min(outcome.failed.retry_after_ms orelse history_retry_ms, std.time.ms_per_day)))),
            };
            any = true;
        }
        const is_invite = self.invite_action_id != null and self.invite_action_id.? == act.id;
        if (is_invite) self.invite_action_id = null;
        const is_leave = self.leave_action_id != null and self.leave_action_id.? == act.id;
        if (is_leave) self.leave_action_id = null;
        const is_devices = self.devices_action_id != null and self.devices_action_id.? == act.id;
        if (is_devices) self.devices_action_id = null;
        if (self.search.complete(&act)) {
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        const completion = self.spaces.complete(&act);
        if (completion != .other) {
            if (completion == .notice) self.setNotice(completion.notice);
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.invites.complete(act.id, outcome)) {
            // The room is selected once sync delivers it, so `.room_id` must not select it now.
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        const transfer_idx = self.findTransferIndex(act.id);
        var moved_action = false;
        if (!is_silent) any = true;
        if (act.request == .set_device_trust) self.trustChanged(act.request.set_device_trust.user_id, act.request.set_device_trust.device_id, outcome == .done);
        switch (outcome) {
            .done => {
                if (transfer_idx) |ti| {
                    const kind = self.transfers.items[ti].kind;
                    var removed = self.transfers.orderedRemove(ti);
                    removed.deinit();
                    if (kind == .save) {
                        self.setNotice("Media saved to disk");
                    }
                } else if (is_invite) {
                    self.invite_input.set("");
                    self.setNotice("Invitation sent");
                } else if (is_leave) {
                    self.setNotice("Left room");
                } else if (act.request == .pin_message) {
                    self.setNotice(if (act.request.pin_message.pinned) "Message pinned" else "Message unpinned");
                }
            },
            .backfilled => |b| {
                if (b.saved > 0) {
                    self.reader.dirty = true;
                    self.media_reader.dirty = true;
                }
            },
            .room_id => |rid| {
                self.spaces.join_input.set("");
                self.spaces.create_input.set("");
                self.queueSelect(rid);
                self.setNotice("Joined room");
            },
            .devices => |devs| {
                if (self.inspected_devices) |*old| old.deinit();
                self.inspected_devices = null;
                const owner = self.devices_target_user orelse if (devs.len > 0) devs[0].user_id else "";
                if (owner.len > 0) {
                    if (gpa.alloc(InspectedDevices.DeviceEntry, devs.len)) |entries| {
                        var filled: usize = 0;
                        var ok = true;
                        for (devs, 0..) |d, di| {
                            const did = gpa.dupe(u8, d.device_id) catch {
                                ok = false;
                                break;
                            };
                            const dn: ?[]u8 = if (d.display_name) |n| (gpa.dupe(u8, n) catch null) else null;
                            entries[di] = .{
                                .device_id = did,
                                .display_name = dn,
                                .verified = d.is_verified,
                                .cross_signing_trusted = d.is_cross_signing_trusted,
                                .blocked = d.local_trust == .blacklisted,
                            };
                            filled += 1;
                        }
                        if (ok) {
                            if (gpa.dupe(u8, owner)) |uid_copy| {
                                self.inspected_devices = .{ .user_id = uid_copy, .devices = entries };
                            } else |_| {
                                for (entries[0..filled]) |e| {
                                    gpa.free(e.device_id);
                                    if (e.display_name) |n| gpa.free(n);
                                }
                                gpa.free(entries);
                            }
                        } else {
                            for (entries[0..filled]) |e| {
                                gpa.free(e.device_id);
                                if (e.display_name) |n| gpa.free(n);
                            }
                            gpa.free(entries);
                        }
                    } else |_| {}
                }
                if (self.devices_target_user) |u| {
                    gpa.free(u);
                    self.devices_target_user = null;
                }
            },
            .verification => self.setNotice("Verification request sent"),
            .media => |m| {
                if (transfer_idx) |ti| {
                    var removed = self.transfers.orderedRemove(ti);
                    defer removed.deinit();
                    if (removed.cache_key) |k| {
                        if (self.auto_fetched.getPtr(std.hash.Wyhash.hash(0, k))) |loaded| loaded.* = true;
                        if (!self.image_cache.put(k, m.bytes, m.content_type)) self.image_cache.putBroken(k);
                    }
                } else {
                    var key_buf: [256]u8 = undefined;
                    const src: ?matrix.media_events.Source = switch (act.request) {
                        .fetch_media => |r| r.source,
                        .fetch_thumbnail => |r| r.content.source,
                        else => null,
                    };
                    if (src) |s| {
                        if (ImageCache.sourceKey(&key_buf, s)) |k| {
                            if (!self.image_cache.put(k, m.bytes, m.content_type)) self.image_cache.putBroken(k);
                        }
                    }
                }
                if (!is_silent) self.setNotice("Media downloaded to local cache");
            },
            .sent => {
                if (transfer_idx) |ti| {
                    var removed = self.transfers.orderedRemove(ti);
                    removed.deinit();
                }
                self.reader.dirty = true;
                self.media_reader.dirty = true;
                self.setNotice("Media sent");
            },
            .failed => |fail| {
                if (transfer_idx) |ti| {
                    if (self.transfers.items[ti].quiet) {
                        var removed = self.transfers.orderedRemove(ti);
                        removed.deinit();
                    } else {
                        const t = &self.transfers.items[ti];
                        t.state = if (fail.kind == .canceled) .canceled else .failed;
                        t.failure = fail.kind;
                        if (t.failed_action) |*old| old.deinit();
                        if (!act.hasSecrets()) {
                            t.failed_action = act;
                            moved_action = true;
                        }
                    }
                }
                if (!is_silent) {
                    var msg_buf: [96]u8 = undefined;
                    const txt = std.fmt.bufPrint(&msg_buf, "Action failed: {s}", .{@tagName(fail.kind)}) catch "Action failed";
                    self.setNotice(txt);
                }
            },
            else => {},
        }
        if (!moved_action) act.deinit();
        idx += 1;
    }
    actions.deinit(gpa);
    return any;
}

/// Reads the devices again, or marks the one that stayed as it was.
fn trustChanged(self: *Workspace, user_id: Text, device_id: Text, done: bool) void {
    const inspected = self.inspected_devices orelse return;
    if (!std.mem.eql(u8, inspected.user_id, user_id)) return;
    if (!done) {
        for (inspected.devices) |*device| {
            if (std.mem.eql(u8, device.device_id, device_id)) device.failed = true;
        }
        return;
    }
    if (self.devices_target_user) |old| gpa.free(old);
    self.devices_target_user = gpa.dupe(u8, user_id) catch null;
    self.devices_action_id = self.worker.submit(.{ .user_devices = .{ .user_id = user_id } });
}

pub fn pollWorker(self: *Workspace, io: std.Io, root: Text, session: *@import("matrix").auth.Session, store: SecretStore, remembered: bool) ?Text {
    const worker_changed = self.worker.poll(io, root, session, store, remembered);
    const drafts_changed = self.applyDraftAcknowledgements();
    const actions_changed = self.applyCompletedActions(io);
    if (worker_changed or drafts_changed) {
        self.reader.dirty = true;
        self.media_reader.dirty = true;
    }
    if (actions_changed) self.reader.dirty = true;
    return self.worker.invalid_reason;
}

fn openSearch(self: *Workspace, c: *ui.Context) void {
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.search.open(if (self.main_view == .search) self.search.restore_focus else c.focus);
    self.main_view = .search;
    c.changed = true;
}

fn closeSearch(self: *Workspace, c: *ui.Context) void {
    self.main_view = .timeline;
    c.focus = self.search.restore_focus;
    c.changed = true;
}

fn handleShortcuts(self: *Workspace, c: *ui.Context) void {
    if (self.picture_viewer.keys(c)) return;
    MessageText.copyShortcut(c);
    if (c.shortcut(.{ .key = 'k', .cmd = true })) {
        self.quick_switcher_open = !self.quick_switcher_open;
        self.command_palette_open = false;
        if (self.quick_switcher_open) {
            self.overlay_query.set("");
            self.overlay_query.focus();
        }
    } else if (c.shortcut(.{ .key = 'p', .cmd = true, .shift = true })) {
        self.command_palette_open = !self.command_palette_open;
        self.quick_switcher_open = false;
        if (self.command_palette_open) {
            self.command_query.set("");
            self.command_query.focus();
        }
    } else if (c.shortcut(.{ .key = ',', .cmd = true })) {
        self.quick_switcher_open = false;
        self.command_palette_open = false;
        self.main_view = if (self.main_view == .settings) .timeline else .settings;
    } else if (c.shortcut(.{ .key = 'f', .cmd = true, .shift = true })) {
        self.quick_switcher_open = false;
        self.command_palette_open = false;
        // The settings screen and a compact room have no room list.
        const compact = c.size.w < design.space.compact_breakpoint;
        if (compact or self.main_view == .settings) self.main_view = .timeline;
        if (compact) self.show_room = false;
        self.query.focus();
    } else if (c.shortcut(.{ .key = 'f', .cmd = true })) {
        self.openSearch(c);
    } else if (c.shortcut(.{ .key = ui.Shortcut.escape })) {
        if (self.quick_switcher_open) {
            self.quick_switcher_open = false;
        } else if (self.command_palette_open) {
            self.command_palette_open = false;
        } else if ((self.main_view == .timeline or self.main_view == .moderation) and self.moderation.escape()) {
            c.changed = true;
        } else if (self.main_view == .timeline and self.message_actions.escape()) {
            return;
        } else if (self.main_view == .search) {
            self.closeSearch(c);
        } else if (self.main_view != .timeline) {
            self.main_view = .timeline;
        } else if (self.side_panel_open) {
            self.side_panel_open = false;
        }
    }
}

/// Alt+Up and Alt+Down go through the rooms of the list, with Shift only through those with something new.
fn stepRoom(self: *Workspace, c: *ui.Context, rooms: []const Inbox.Room, space: ?Inbox.Space) void {
    const Step = struct { key: u21, back: bool, unread: bool };
    const step = for ([_]Step{
        .{ .key = ui.Shortcut.up, .back = true, .unread = false },
        .{ .key = ui.Shortcut.down, .back = false, .unread = false },
        .{ .key = ui.Shortcut.up, .back = true, .unread = true },
        .{ .key = ui.Shortcut.down, .back = false, .unread = true },
    }) |step| {
        if (c.shortcut(.{ .key = step.key, .alt = true, .shift = step.unread })) break step;
    } else return;
    const current = for (rooms, 0..) |room, i| {
        if (std.mem.eql(u8, self.selected orelse "", room.id)) break i;
    } else 0;
    if (rooms.len == 0) return;
    for (1..rooms.len) |n| {
        const room = rooms[(current + if (step.back) rooms.len - n else n) % rooms.len];
        if (space) |s| if (!s.contains(room.id)) continue;
        if (!matchesFilter(room, self.room_filter, self.query.text())) continue;
        if (step.unread and room.notification_count == 0 and room.highlight_count == 0) continue;
        self.queueSelect(room.id);
        self.show_room = true;
        self.main_view = .timeline;
        return;
    }
}

fn viewSpacesRail(
    self: *Workspace,
    c: *ui.Context,
    sys: design.System,
    preset: *usize,
    total_mentions: u64,
    user_id: Text,
    spaces: []const Inbox.Space,
) void {
    const tk = sys.tokens;
    ui.key(c, "ws-rail");
    const rail = ui.div(c).column().w(design.space.rail).hFull().bg(tk.surface_lowest).py(12).itemsCenter().gap(8);
    defer rail.end();

    if (design.railButton(c, "rail-home", .home, null, self.space_id == null and self.main_view == .home, 0, false, sys, "Home")) {
        if (self.space_id != null) {
            self.selectSpace(null);
            self.main_view = .timeline;
        } else {
            self.main_view = if (self.main_view == .home) .timeline else .home;
        }
    }

    ui.div(c).w(24).h(1).bg(tk.surface_highest).end();

    {
        // Scrolls, so many Spaces cannot push the buttons below off the window.
        const list = ui.div(c).column().maxH(@max(36, c.size.h - 440)).scrollY().itemsCenter().gap(8);
        defer list.end();
        for (spaces) |space| {
            if (!space.top_level) continue;
            const current = std.mem.eql(u8, self.space_id orelse "", space.id);
            const key = c.print("rail-space:{s}", .{space.id});
            if (design.railButton(c, key, null, monogram(c, space.title), current, 0, false, sys, c.print("{s}", .{design.clip(space.title)}))) {
                // A second click goes back to the conversation.
                if (current and self.main_view == .space_overview) {
                    self.main_view = .timeline;
                } else {
                    if (!current) self.selectSpace(space.id);
                    self.main_view = .space_overview;
                }
            }
        }
    }
    ui.div(c).w(24).h(1).bg(tk.surface_highest).end();
    if (design.railButton(c, "rail-dms", .forum, null, self.main_view == .timeline and self.room_filter == .direct, 0, false, sys, "Direct messages")) {
        self.room_filter = if (self.room_filter == .direct) .all else .direct;
        self.main_view = .timeline;
    }
    if (design.railButton(c, "rail-mentions", .bell, null, self.main_view == .timeline and self.room_filter == .mentions, total_mentions, false, sys, "Mentions")) {
        self.room_filter = if (self.room_filter == .mentions) .all else .mentions;
        self.main_view = .timeline;
    }
    if (design.railButton(c, "rail-media", .folder, null, self.main_view == .media_files, 0, false, sys, "Media & Files")) {
        self.main_view = if (self.main_view == .media_files) .timeline else .media_files;
    }
    if (design.railButton(c, "rail-diag", if (self.worker.offline or self.worker.storage_failed) .cloud_off else .check_circle, null, self.main_view == .diagnostics, 0, false, sys, "Sync Diagnostics")) {
        self.main_view = if (self.main_view == .diagnostics) .timeline else .diagnostics;
    }
    if (design.railButton(c, "rail-add-space", .plus, null, self.space_id == null and self.main_view == .space_overview, 0, true, sys, "Explore & create rooms or spaces")) {
        self.selectSpace(null);
        self.main_view = .space_overview;
        c.changed = true;
    }

    ui.spacer(c);

    if (design.railButton(c, "rail-theme", .contrast, null, false, 0, false, sys, "Cycle theme preset")) {
        preset.* = (preset.* + 1) % design.presets.len;
        c.changed = true;
    }
    if (design.railButton(c, "rail-settings", .settings, null, self.main_view == .settings, 0, false, sys, "Settings (Ctrl+,)")) {
        self.main_view = if (self.main_view == .settings) .timeline else .settings;
    }
    const avatar_btn = ui.div(c).size(32, 32).roundedFull().bg(tk.surface_high).border(tk.outline_variant).borderW(1).center().tooltip(user_id, .{}).control();
    self.avatars.view(c, avatar_btn, user_id, initial(user_id), 32, 16, 11);
    const status_dot = ui.div(c).absolute().offset(22, 22).size(9, 9).roundedFull().bg(if (self.worker.offline) tk.warning else tk.success).border(tk.surface_lowest).borderW(1.5);
    status_dot.end();
    avatar_btn.end();
    if (avatar_btn.clicked()) {
        self.main_view = .settings;
        self.settings.tab = .account;
    }
}

fn viewSidePanel(
    self: *Workspace,
    c: *ui.Context,
    io: std.Io,
    sys: design.System,
    room: Inbox.Room,
    user_id: Text,
    is_preview: bool,
) void {
    const tk = sys.tokens;
    design.vLine(c, tk.outline_variant);
    ui.key(c, "ws-side-panel");
    const panel_w = if (self.side_panel_tab == .threads and c.size.w >= 1120) design.space.thread_panel else design.space.side_panel;
    const panel = ui.div(c).column().w(panel_w).hFull().bg(tk.surface_low);
    defer panel.end();

    // Tab strip (flush with the 48px unified Stitch navbar)
    {
        const hdr = ui.div(c).row().wFull().h(48).px(8).itemsCenter().gap(4).bg(tk.surface_low);
        if (design.tabButton(c, "sp-details", "Details", self.side_panel_tab == .details, sys)) self.side_panel_tab = .details;
        if (design.tabButton(c, "sp-members", "Members", self.side_panel_tab == .members, sys)) self.side_panel_tab = .members;
        if (design.tabButton(c, "sp-files", "Files", self.side_panel_tab == .files, sys)) self.side_panel_tab = .files;
        if (design.tabButton(c, "sp-threads", "Threads", self.side_panel_tab == .threads, sys)) self.side_panel_tab = .threads;
        if (design.tabButton(c, "sp-pinned", "Pinned", self.side_panel_tab == .pinned, sys)) self.side_panel_tab = .pinned;
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (self.side_panel_tab == .threads) {
        const crypto_ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
        const read_only = is_preview or (room.encrypted and !crypto_ready);
        const live: ?ThreadView.Live = if (is_preview or self.message_actions.env == null) null else blk: {
            const root = self.active_thread_root orelse break :blk .{ .actions = &self.message_actions };
            const entry = self.threadDraft(room.id, root) catch break :blk .{ .actions = &self.message_actions };
            break :blk .{ .actions = &self.message_actions, .draft = &entry.draft.buffer, .draft_key = entry.key };
        };
        const t_act = self.threads.view(
            c,
            sys,
            gpa,
            room.title,
            user_id,
            read_only,
            is_preview,
            self.shown_messages,
            self.active_thread_root,
            live,
        );
        switch (t_act) {
            .select_thread => |rid| {
                self.setActiveThreadRoot(rid);
                c.changed = true;
            },
            .back_to_list => {
                self.setActiveThreadRoot(null);
                c.changed = true;
            },
            .none => {},
        }
        return;
    }

    const scroll = ui.div(c).column().wFull().grow().scrollY().p(14).gap(14);
    defer scroll.end();

    switch (self.side_panel_tab) {
        .details => {
            ui.text(c, "ROOM IDENTITY", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            const card = design.sectionCard(c, sys);
            const t_row = ui.div(c).row().wFull().itemsCenter().gap(8);
            design.icon(c, if (room.encrypted) .lock else .tag, 16, if (room.encrypted) tk.success else tk.on_surface_variant);
            ui.text(c, room.title, .{ .size = 15, .weight = .bold, .truncate = .ellipsis });
            t_row.end();
            ui.text(c, room.id, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            const chip_row = ui.div(c).row().wFull().gap(6).wrapRows(4);
            design.statusChip(c, sys, if (room.encrypted) "Encrypted" else "Unencrypted", if (room.encrypted) .success else .warning);
            if (!is_preview and room.joined_member_count > 0) {
                const mc = room.joined_member_count;
                design.statusChip(c, sys, c.print("{d} {s}", .{ mc, if (mc == 1) "member" else "members" }), .neutral);
            }
            if (is_preview) design.statusChip(c, sys, "Preview", .neutral);
            chip_row.end();
            card.end();

            if (!is_preview) {
                const mgmt = design.sectionCard(c, sys);
                ui.text(c, "Room management", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
                if (self.action_notice) |msg| {
                    ui.text(c, msg, .{ .size = 11, .color = tk.info, .wrap = true });
                }
                const inv_submitted = ui.textField(c, &self.invite_input, .{
                    .placeholder = "@user:server.org",
                    .width = .fill,
                    .size = 12,
                }).submitted;
                self.trackEditId(self.invite_input.last_id);
                const inv_clicked = ui.button(c, if (self.invite_action_id != null) "Inviting..." else "Invite user", .{
                    .variant = .primary,
                    .width = .fill,
                    .size = 12,
                    .focusable = true,
                }).clicked;
                if ((inv_submitted or inv_clicked) and self.invite_action_id == null) {
                    const target = std.mem.trim(u8, self.invite_input.text(), " \t\r\n");
                    if (target.len > 0) {
                        if (self.worker.inviteUser(room.id, target)) |aid| {
                            self.invite_action_id = aid;
                            self.setNotice("Sending invitation...");
                        } else {
                            self.setNotice("Could not send invitation.");
                        }
                        c.changed = true;
                    }
                }
                design.hLine(c, tk.outline_variant);
                if (ui.button(c, if (self.leave_action_id != null) "Leaving..." else "Leave room", .{
                    .variant = .danger,
                    .width = .fill,
                    .size = 12,
                    .focusable = true,
                }).clicked and self.leave_action_id == null) {
                    if (self.worker.leaveRoom(room.id)) |aid| {
                        self.leave_action_id = aid;
                        self.echoes.leave(room.id, aid);
                    } else {
                        self.setNotice("Could not leave room.");
                    }
                    c.changed = true;
                }
                mgmt.end();
            }

            if (room.notify_mode) |mode| if (Notifications.roomModeView(c, sys, mode)) |picked| {
                self.setNotifyMode(room.id, picked);
                c.changed = true;
            };

            const actions = design.sectionCard(c, sys);
            ui.text(c, "Quick views", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
            if (!is_preview and ui.button(c, "Room moderation & access", .{ .variant = .ghost, .width = .fill, .size = 12, .focusable = true }).clicked) {
                self.main_view = .moderation;
                self.moderation.full_tab = .general;
                c.changed = true;
            }
            if (ui.button(c, "Open media & files", .{ .variant = .ghost, .width = .fill, .size = 12, .focusable = true }).clicked) {
                self.main_view = .media_files;
            }
            if (ui.button(c, "Open Space Directory", .{ .variant = .ghost, .width = .fill, .size = 12, .focusable = true }).clicked) {
                self.main_view = .space_overview;
            }
            if (ui.button(c, "Sync Diagnostics", .{ .variant = .ghost, .width = .fill, .size = 12, .focusable = true }).clicked) {
                self.main_view = .diagnostics;
            }
            actions.end();
            // Last, because it appears late and would move what is below it under the pointer.
            self.moderation.settings(c, sys);
        },
        .members => {
            ui.text(c, "Room members", .{ .size = 12, .weight = .semibold, .color = tk.on_surface_variant });
            if (is_preview) {
                const sample_members = [_][3][]const u8{
                    .{ "ER", "Elena Rostova", "@elena:zatrix.dev" },
                    .{ "MV", "Marcus Vance", "@mvance:matrix.org" },
                    .{ "ST", "Sora Takahashi", "@sora:zatrix.dev" },
                    .{ initial(user_id), user_id, "You" },
                };
                for (sample_members) |m| {
                    ui.key(c, m[1]);
                    const row = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                    const av = ui.div(c).size(28, 28).rounded(sys.radius).bg(tk.surface_high).center();
                    ui.text(c, m[0], .{ .size = 10, .weight = .bold });
                    av.end();
                    const col = ui.div(c).column().grow().gap(1);
                    ui.text(c, m[1], .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
                    ui.text(c, m[2], .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
                    col.end();
                    row.end();
                }
            } else {
                const crypto_ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
                const own = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                const row = ui.div(c).row().wFull().gap(10).itemsCenter().control();
                const own_hit = c.interact(row.index, .{ .focusable = true });
                c.addA11y(row.index, .button, "You (signed in)", "", false, true);
                const av = ui.div(c).size(28, 28).rounded(sys.radius).bg(tk.surface_high).center();
                self.avatars.view(c, av, user_id, initial(user_id), 28, sys.radius, 10);
                av.end();
                const col = ui.div(c).column().grow().gap(1);
                ui.text(c, user_id, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
                ui.text(c, "You (signed in)", .{ .size = 11, .color = tk.on_surface_variant });
                col.end();
                row.end();
                if (own_hit.clicked) self.moderation.open(c, user_id);
                own.end();

                var other_count: usize = 0;
                for (room.members) |member| {
                    if (std.mem.eql(u8, member.user_id, user_id)) continue;
                    other_count += 1;
                    ui.key(c, c.print("mem:{s}", .{member.user_id}));
                    const mcard = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                    if (Moderation.person(c, sys, &self.avatars, member.user_id, member.display_name)) self.moderation.open(c, member.user_id);
                    if (crypto_ready) {
                        const act_row = ui.div(c).row().wFull().gap(6);
                        if (ui.button(c, "Verify", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                            _ = self.worker.submit(.{ .request_room_verification = .{ .user_id = member.user_id, .room_id = room.id } });
                            self.setNotice("Verification request sent");
                            c.changed = true;
                        }
                        if (ui.button(c, "Devices", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                            if (self.devices_target_user) |old| gpa.free(old);
                            self.devices_target_user = gpa.dupe(u8, member.user_id) catch null;
                            self.devices_action_id = self.worker.submit(.{ .user_devices = .{ .user_id = member.user_id } });
                            c.changed = true;
                        }
                        act_row.end();
                    }
                    if (self.inspected_devices) |insp| {
                        if (std.mem.eql(u8, insp.user_id, member.user_id)) {
                            design.hLine(c, tk.outline_variant);
                            if (insp.devices.len == 0) {
                                ui.text(c, "No devices reported.", .{ .size = 11, .color = tk.on_surface_variant });
                            } else {
                                for (insp.devices) |dev| {
                                    ui.key(c, c.print("dev:{s}", .{dev.device_id}));
                                    const drow = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(6);
                                    ui.text(c, dev.display_name orelse dev.device_id, .{ .size = 11, .truncate = .ellipsis });
                                    const trusted = dev.verified or dev.cross_signing_trusted;
                                    if (dev.blocked) design.statusChip(c, sys, "Blocked", .danger) else design.statusChip(c, sys, if (trusted) "Verified" else "Unverified", if (trusted) .success else .warning);
                                    drow.end();
                                    if (ui.button(c, if (dev.blocked) "Unblock" else "Block device", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                                        _ = self.worker.submit(.{ .set_device_trust = .{ .user_id = member.user_id, .device_id = dev.device_id, .trust = if (dev.blocked) .unset else .blacklisted } });
                                        c.changed = true;
                                    }
                                    if (dev.failed) ui.text(c, "That did not work. Try again.", .{ .size = 11, .color = tk.warning, .wrap = true });
                                }
                                ui.text(c, "A blocked device gets no new message keys from you. It can still read what it already received.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
                            }
                        }
                    }
                    mcard.end();
                }
                self.moderation.others(c, sys);
                if (other_count == 0) {
                    ui.text(c, "Other room members are not listed here yet.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
                }
            }
        },
        .files => {
            const mf_act = self.media.viewPanel(c, sys, self.media_reader.messages.items, &self.image_cache, is_preview);
            switch (mf_act) {
                .fetch => |f| {
                    _ = self.requestFetchMedia(f.source, f.content_type, f.label);
                    c.changed = true;
                },
                .save => |sv| {
                    self.openSaveDialogAndSave(sv.source, sv.filename);
                    c.changed = true;
                },
                .show => |content| self.picture_viewer.open(c, content, self.selected),
                .back, .none => {},
            }
            self.renderTransferBar(c, io, sys, true);
            if (ui.button(c, "Open full browser", .{ .variant = .ghost, .width = .fill, .size = 12, .focusable = true }).clicked) {
                self.main_view = .media_files;
            }
        },
        .pinned => {
            ui.text(c, "PINNED MESSAGES", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            if (is_preview) {
                const card = design.sectionCard(c, sys);
                ui.text(c, "Pinned in Zatrix design", .{ .size = 12, .weight = .semibold });
                ui.text(c, "Compare Mono, Paper, and Cobalt presets before cutting the 0.3 preview.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
                card.end();
            } else if (room.pinned_event_ids.len == 0) {
                const card = design.sectionCard(c, sys);
                ui.text(c, "No pinned messages in this room.", .{ .size = 12, .color = tk.on_surface_variant, .wrap = true });
                card.end();
            } else {
                for (room.pinned_event_ids) |eid| {
                    ui.key(c, c.print("pin:{s}", .{eid}));
                    const card = design.sectionCard(c, sys);
                    var found: ?Inbox.Message = null;
                    for (self.reader.messages.items) |m| {
                        if (m.event_id) |mid| {
                            if (std.mem.eql(u8, mid, eid)) {
                                found = m;
                                break;
                            }
                        }
                    }
                    if (found) |msg| {
                        const hdr = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(6);
                        ui.text(c, msg.sender, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
                        ui.text(c, msg.time, .{ .size = 11, .color = tk.on_surface_variant });
                        hdr.end();
                        ui.text(c, msg.body, .{ .size = 12, .color = sys.theme.text, .wrap = true });
                    } else {
                        ui.text(c, eid, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
                        ui.text(c, "This message is older than the loaded ones.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
                    }
                    const act_row = ui.div(c).row().wFull().gap(6);
                    if (ui.button(c, "Show message", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                        self.search.startJump(room.id, eid);
                        self.main_view = .timeline;
                        c.changed = true;
                    }
                    if (self.moderation.state()) |found_state| if (found_state.pin != .denied) {
                        if (ui.button(c, "Unpin", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                            _ = self.worker.submit(.{ .pin_message = .{ .room_id = room.id, .event_id = eid, .pinned = false } });
                            c.changed = true;
                        }
                    };
                    act_row.end();
                    card.end();
                }
            }
        },
        .threads => unreachable,
    }
}

/// Whether the quick switcher lists the room.
fn switches(room: Inbox.Room, q: Text, forwarding: bool, ready: bool) bool {
    if (q.len > 0 and std.ascii.findIgnoreCase(room.title, q) == null) return false;
    return !forwarding or !room.encrypted or ready;
}

/// Picks a room to open, or the one that gets the message to forward.
fn viewQuickSwitcher(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, rooms: []const Inbox.Room) void {
    const tk = sys.tokens;
    const forward = self.message_actions.forward;
    const ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(80).px(16).occlude();
    defer backdrop.end();
    const modal = ui.div(c).column().w(@min(500, c.size.w - 32)).rounded(design.radii.md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().occlude();
    defer modal.end();

    const bar = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8);
    design.icon(c, .search, 16, tk.on_surface_variant);
    // Copied, as the field can move its text.
    const q = c.print("{s}", .{std.mem.trim(u8, self.overlay_query.text(), " ")});
    // The arrows start again with another text.
    const query_hash = std.hash.Wyhash.hash(0, q);
    if (query_hash != self.overlay_hash) self.overlay_room = null;
    self.overlay_hash = query_hash;
    var moved = false;
    var matches: usize = 0;
    var index: ?usize = null;
    for (rooms) |room| if (switches(room, q, forward != null, ready)) {
        if (self.overlay_room == std.hash.Wyhash.hash(0, room.id)) index = matches;
        matches += 1;
    };
    if (matches > 0) if (design.takeListKey(c, false)) |key| {
        index = ((index orelse 0) + if (key == .up) matches - 1 else 1) % matches;
        moved = true;
    };
    const field = ui.textField(c, &self.overlay_query, .{ .placeholder = if (forward == null) "Jump to room..." else "Forward to room...", .width = .fill, .size = 13 });
    self.trackEditId(self.overlay_query.last_id);
    if (design.iconButton(c, "qs-close", .close, false, sys, "Close (Escape)")) {
        self.quick_switcher_open = false;
    }
    bar.end();
    if (forward) |f| if (f.encrypted) {
        const note = ui.div(c).wFull().px(12).pb(8);
        ui.text(c, "This message is encrypted. In a room without a lock, the server can read it.", .{ .size = 11, .color = tk.warning, .wrap = true });
        note.end();
    };
    design.hLine(c, tk.outline_variant);

    const list = ui.div(c).column().wFull().maxH(280).scrollY().p(6).gap(2);
    const list_id = list.c.node(list.index).id;
    var count: usize = 0;
    for (rooms) |room| {
        if (!switches(room, q, forward != null, ready)) continue;
        const current = count == index orelse 0;
        if (moved and current) self.overlay_room = std.hash.Wyhash.hash(0, room.id);
        count += 1;
        ui.key(c, c.print("qs:{s}", .{room.id}));
        const row = ui.div(c).row().wFull().px(10).py(8).gap(8).itemsCenter().rounded(sys.radius).bg(if (current) tk.primary_tint else tk.surface_low).hover(tk.surface_high).control();
        if (moved and current) if (c.rects.get(c.node(row.index).id)) |r| if (c.rects.get(list_id)) |box| {
            const scroll = c.scroll.get(list_id) orelse 0;
            if (r.y < box.y) ui.setScrollOffset(c, list_id, .y, @max(0, scroll - (box.y - r.y) - 6));
            if (r.y + r.h > box.y + box.h) ui.setScrollOffset(c, list_id, .y, scroll + (r.y + r.h - box.y - box.h) + 6);
        };
        design.icon(c, if (room.encrypted) .lock else .tag, 14, if (room.encrypted) tk.success else tk.on_surface_variant);
        ui.text(c, room.title, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        ui.spacer(c);
        if (room.highlight_count > 0) {
            design.badge(c, c.print("@ {d}", .{room.highlight_count}), tk.mention, tk.on_mention, null);
        } else if (room.notification_count > 0) {
            design.badge(c, c.print("{d}", .{room.notification_count}), tk.surface_high, sys.theme.text, tk.outline_variant);
        }
        row.end();
        // Enter never sends a message to a room nobody named.
        if (row.clicked() or (field.submitted and current and (forward == null or q.len > 0 or index != null))) {
            if (forward) |f| {
                if (self.echoes.send(io, &self.worker, room.id, f.body))
                    self.setStagedNotice(c.print("Forwarded to {s}", .{room.title}))
                else
                    self.setStagedNotice("Could not forward the message.");
            } else {
                self.queueSelect(room.id);
                self.show_room = true;
                self.main_view = .timeline;
            }
            self.quick_switcher_open = false;
            c.changed = true;
        }
    }
    if (count == 0) {
        ui.text(c, "No matching rooms", .{ .size = 12, .color = tk.on_surface_variant });
    }
    list.end();
}

fn viewCommandPalette(self: *Workspace, c: *ui.Context, sys: design.System, preset: *usize) void {
    const tk = sys.tokens;
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(80).px(16).occlude();
    defer backdrop.end();
    const modal = ui.div(c).column().w(@min(500, c.size.w - 32)).rounded(design.radii.md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().occlude();
    defer modal.end();

    const bar = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8);
    design.icon(c, .search, 16, tk.on_surface_variant);
    _ = ui.textField(c, &self.command_query, .{ .placeholder = "Type a command...", .width = .fill, .size = 13 });
    self.trackEditId(self.command_query.last_id);
    if (design.iconButton(c, "cp-close", .close, false, sys, "Close (Escape)")) {
        self.command_palette_open = false;
    }
    bar.end();
    design.hLine(c, tk.outline_variant);

    const Cmd = struct { label: []const u8, hint: []const u8, id: usize };
    const cmds = [_]Cmd{
        .{ .label = "Open settings", .hint = "Ctrl+,", .id = 0 },
        .{ .label = "Cycle theme (Mono / Paper / Cobalt)", .hint = "Theme", .id = 1 },
        .{ .label = "Open space directory", .hint = "Spaces", .id = 2 },
        .{ .label = "Open media & files", .hint = "Files", .id = 3 },
        .{ .label = "Open sync diagnostics", .hint = "Status", .id = 4 },
        .{ .label = "Toggle side panel", .hint = "Panel", .id = 5 },
        .{ .label = "Open threads", .hint = "Threads", .id = 6 },
        .{ .label = "Clear room filters", .hint = "Filter", .id = 7 },
        .{ .label = "Search messages", .hint = "Ctrl+F", .id = 8 },
    };

    const list = ui.div(c).column().wFull().maxH(300).scrollY().p(6).gap(2);
    const q = self.command_query.text();
    for (cmds) |cmd| {
        if (q.len > 0 and std.ascii.findIgnoreCase(cmd.label, q) == null) continue;
        ui.key(c, c.print("cmd:{d}", .{cmd.id}));
        const row = ui.div(c).row().wFull().px(10).py(8).itemsCenter().justifyBetween().rounded(sys.radius).hover(tk.surface_high).control();
        ui.text(c, cmd.label, .{ .size = 13, .weight = .medium });
        design.kbdTag(c, sys, cmd.hint);
        row.end();
        if (row.clicked()) {
            self.command_palette_open = false;
            switch (cmd.id) {
                0 => self.main_view = .settings,
                1 => preset.* = (preset.* + 1) % design.presets.len,
                2 => self.main_view = .space_overview,
                3 => self.main_view = .media_files,
                4 => self.main_view = .diagnostics,
                5 => {
                    self.main_view = .timeline;
                    self.side_panel_open = !self.side_panel_open;
                },
                6 => {
                    self.main_view = .timeline;
                    self.side_panel_open = true;
                    self.side_panel_tab = .threads;
                },
                7 => {
                    self.room_filter = .all;
                    self.query.set("");
                },
                8 => self.openSearch(c),
                else => {},
            }
            c.changed = true;
        }
    }
    list.end();
}

/// A new recovery key is lost once its panel goes, so nothing in the app navigates away from it.
fn holdRecoveryKey(self: *Workspace, c: *ui.Context) void {
    if (!self.setup.holdsKey()) return;
    self.picture_viewer.close(c);
    if (self.main_view == .settings and self.settings.tab == .account and !self.quick_switcher_open and !self.command_palette_open) return;
    self.main_view = .settings;
    self.settings.tab = .account;
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    c.changed = true;
    c.frameIn(0);
}

fn viewPicture(self: *Workspace, c: *ui.Context, sys: design.System) void {
    if (!self.picture_viewer.view(c, sys, &self.image_cache, self.selected)) return;
    const shown = self.picture_viewer.shown orelse return;
    self.openSaveDialogAndSave(shown.source, shown.label);
    c.changed = true;
}

/// Runs after the frame was built, so that it sees where its clicks led.
fn settleSetup(self: *Workspace, c: *ui.Context) void {
    self.holdRecoveryKey(c);
    if (self.setup.visible and !(self.main_view == .settings and self.settings.tab == .account)) self.setup.leave(c);
}

pub fn view(
    self: *Workspace,
    c: *ui.Context,
    system: design.System,
    io: std.Io,
    root: Text,
    session: ?*const @import("matrix").auth.Session,
    preset: *usize,
) Action {
    // Borrows the frame's room and messages, so it never outlives the frame.
    self.message_actions.env = null;
    self.shown_messages = &.{};
    self.handleShortcuts(c);
    self.holdRecoveryKey(c);
    defer self.settleSetup(c);
    // Over everything else, so after it.
    defer self.viewPicture(c, system);
    defer if (session) |s| if ((self.main_view == .timeline or self.main_view == .moderation) and !self.quick_switcher_open and !self.command_palette_open) self.moderation.card(c, system, self.worker.rooms.items, s.user_id);
    if (session) |signed_in| self.setup.poll(&self.worker, signed_in.user_id);
    // Closed in any way, the room picker forgets the message.
    if (!self.quick_switcher_open) {
        self.message_actions.endForward();
        self.overlay_room = null;
    }
    // Whichever composer shows suggestions says so again.
    self.message_actions.mentions.open = false;
    const tk = system.tokens;
    var action: Action = .none;

    // Apply deferred room selection between build passes so the previous room's state is never
    // rendered against a freshly cleared reader in the same frame.
    if (self.pending_select) |next_id| {
        self.pending_select = null;
        defer gpa.free(next_id);
        self.select(c, io, next_id);
    }
    const compact = c.size.w < design.space.compact_breakpoint;
    const rooms = if (session == null) &sample_rooms else self.echoes.rooms(c.alloc(), self.worker.rooms.items, self.worker.syncs);
    const user_id: Text = if (session) |s| s.user_id else "@alex:example.org";
    const spaces: []const Inbox.Space = if (session == null) &sample_spaces else self.worker.rooms.spaces;
    // The Space was left, or its sync is not there anymore.
    if (self.space_id != null and findSpace(spaces, self.space_id) == null) self.selectSpace(null);
    const space = findSpace(spaces, self.space_id);
    if (self.invites.settle(self.worker.rooms.invites, self.worker.rooms.items)) |id| {
        defer gpa.free(id);
        self.select(c, io, id);
        self.show_room = true;
        self.main_view = .timeline;
    }
    if (!self.quick_switcher_open and !self.command_palette_open and self.main_view != .settings and self.main_view != .search) self.stepRoom(c, rooms, space);
    const active: ?Inbox.Room = for (rooms) |room| {
        if (std.mem.eql(u8, self.selected orelse "", room.id)) break room;
    } else if (rooms.len > 0) rooms[0] else null;
    if (active) |room| {
        if (!std.mem.eql(u8, self.selected orelse "", room.id)) self.select(c, io, room.id);
    } else if (self.selected != null) self.select(c, io, null);
    self.avatars.worker = if (session != null) &self.worker else null;
    self.avatars.load = system.chat.auto_pictures;
    self.avatars.room = null;
    for (self.worker.rooms.items) |*room| if (std.mem.eql(u8, room.id, self.selected orelse "")) {
        self.avatars.room = &room.avatars;
    };
    if (self.main_view != .settings) self.profile.asked = false;
    self.moderation.env = null;
    if (session != null) if (self.selected) |id| {
        self.moderation.env = .{ .worker = &self.worker, .room = id, .generation = self.session_generation, .seen_edit_ids = &self.seen_edit_ids, .avatars = &self.avatars };
        self.moderation.focus(&self.worker, id);
    };
    if (session) |s| if (self.selected) |id| {
        if (self.room_states.getPtr(id)) |rs| {
            var pin = rs.pinnedMinPos();
            if (pin == null and rs.scroll_id != 0 and ui.scrollMax(c, rs.scroll_id) > 0 and !ui.scrollAtEnd(c, rs.scroll_id)) {
                // If the user scrolled away from the bottom on the same frame a sync refresh
                // triggers, pin the oldest currently loaded synced row (or 0 for outbox-only
                // rooms) BEFORE `reader.poll` starts so a 50+ burst cannot evict visible history.
                for (self.reader.messages.items) |m| {
                    if (m.delivery == .synced) {
                        if (m.position) |pos| {
                            pin = if (pin) |cur| @min(cur, pos) else pos;
                        }
                    }
                }
                if (pin == null) pin = rs.last_seen_pos orelse if (rs.has_seen_messages) @as(i64, 0) else null;
            }
            self.reader.setPinnedMinPos(pin);
        }
        self.reader.crypto = &self.worker.crypto;
        self.reader.poll(io, root, s, id, self.worker.offline);
        if (self.main_view == .media_files or (self.side_panel_open and self.side_panel_tab == .files)) {
            self.media_reader.filter = .media;
            self.media_reader.crypto = &self.worker.crypto;
            self.media_reader.poll(io, root, s, id, self.worker.offline);
        }
    };

    if (self.worker.hasPendingCommands() or self.worker.hasPendingActions() or self.pending_select != null) {
        c.frameIn(0.01);
    } else if (self.reader.job != null or self.media_reader.job != null or self.worker.isBusy()) {
        c.frameIn(if (self.reader.job != null or self.media_reader.job != null or !self.worker.ready) 0.05 else 0.25);
    }

    const visible: ?Text = if (self.main_view == .timeline and c.input.window_active and (!compact or self.show_room)) blk: {
        const id = self.selected orelse break :blk null;
        const rs = self.room_states.getPtr(id) orelse break :blk null;
        break :blk if (rs.following) id else null;
    } else null;
    self.notifications.receive(&self.worker.notices, &self.settings, visible);
    if (visible) |id| for (self.worker.rooms.items) |room| if (std.mem.eql(u8, room.id, id)) {
        if (self.echoes.markRead(room)) c.frameIn(0);
    };
    self.counts = .{};
    for (rooms) |r| self.counts.add(r.notification_count, r.highlight_count);
    const total_mentions = self.counts.mentions;

    // Persistent status alert banners
    if (self.worker.storage_failed or self.worker.offline) {
        const msg = if (self.worker.storage_failed) "Local storage unavailable" else "Offline — showing cached rooms";
        if (design.statusBanner(c, system, if (self.worker.storage_failed) .warning else .wifi_off, msg, "Retry", .danger)) {
            self.worker.retry();
            self.reader.dirty = true;
            c.changed = true;
        }
    }
    if (self.worker.save_warning) {
        _ = design.statusBanner(c, system, .warning, session_mod.save_warning_message, null, .warning);
    }

    if (session != null and !(self.main_view == .settings and self.settings.tab == .account) and self.setup.banner(c, system)) {
        self.main_view = .settings;
        self.settings.tab = .account;
        c.changed = true;
    }

    // Explicit keys on body and chat keep timeline scroll IDs stable across compact toggles and banners.
    ui.key(c, "ws-body");
    const body = ui.div(c).row().wFull().grow();
    defer body.end();

    // A. Spaces Rail (desktop only; collapses automatically on <780px)
    if (!compact) {
        self.viewSpacesRail(c, system, preset, total_mentions, user_id, spaces);
        design.vLine(c, tk.outline_variant);
    }

    // Full Settings screen replaces the sidebar with its own category sidebar
    if (self.main_view == .settings) {
        self.settings.system_notifications = if (self.notifications.adapter.isAlwaysUnavailable()) .unavailable else if (self.notifications.failed) .failing else .available;
        const s_act = self.settings.view(c, system, preset, &self.customization, user_id, session == null, .{
            .status = self.worker.crypto.getStatus(),
            .verifications = self.worker.verifications.items,
            .setup = if (session != null) &self.setup else null,
            .worker = &self.worker,
            .profile = if (session != null) &self.profile else null,
            .avatars = &self.avatars,
            .notice = self.action_notice,
            .rooms = rooms,
        });
        switch (s_act) {
            .close => self.main_view = .timeline,
            .sign_out => action = .sign_out,
            .retry_crypto => {
                self.worker.retry();
                c.changed = true;
            },
            .verification_step => |vs| {
                _ = self.worker.submit(.{ .verification_action = .{
                    .user_id = vs.user_id,
                    .flow_id = vs.flow_id,
                    .action = vs.step,
                } });
                c.changed = true;
            },
            .set_room_notifications => |rn| {
                self.setNotifyMode(rn.room_id, rn.mode);
                c.changed = true;
            },
            .none => {},
        }
        if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
        if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
        return action;
    }

    // B. Conversation Sidebar (260px-280px desktop, full width single-pane on compact when no room selected)
    const show_sidebar = if (compact)
        (self.main_view == .timeline and (!self.show_room or active == null))
    else
        true;
    if (show_sidebar) {
        ui.key(c, "ws-side");
        const side_w: f32 = if (compact) c.size.w else if (c.size.w < 1100) 256 else design.space.sidebar_default;
        const side = ui.div(c).column().w(side_w).hFull().bg(tk.surface_low);
        defer side.end();

        // Sidebar 48px Stitch navbar header (Space title + version pill + ⌘K trigger)
        {
            const heading = ui.div(c).row().wFull().h(48).px(12).itemsCenter().gap(8).bg(tk.surface_low);
            ui.text(c, if (session == null) "Zatrix Core" else "Zatrix", .{ .size = 14, .weight = .semibold, .truncate = .ellipsis });
            design.badge(c, if (session == null) "v0.1" else c.print("{d}", .{rooms.len}), tk.surface_high, tk.on_surface_variant, null);
            ui.spacer(c);
            if (!compact and design.kbdButton(c, "sb-qs", "⌘K", system, "Quick switcher (Ctrl+K)")) {
                self.quick_switcher_open = true;
                self.overlay_query.set("");
                self.overlay_query.focus();
            }
            if (compact) {
                if (design.iconButton(c, "sb-settings-m", .settings, false, system, "Settings")) {
                    self.main_view = .settings;
                }
            }
            heading.end();
        }
        design.hLine(c, tk.outline_variant);
        if (space) |selected_space| {
            const row = ui.div(c).row().wFull().px(12).py(6).itemsCenter().gap(8);
            ui.text(c, design.clip(selected_space.title), .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
            ui.spacer(c);
            const all = design.link(c, "Show all");
            row.end();
            if (all) {
                self.selectSpace(null);
                if (self.main_view == .space_overview) self.main_view = .timeline;
                c.changed = true;
            }
        }

        // Search input & filter pills
        {
            const controls = ui.div(c).column().wFull().p(10).gap(8);
            _ = ui.textField(c, &self.query, .{ .placeholder = "Filter rooms...", .width = .fill, .size = system.control });
            self.trackEditId(self.query.last_id);
            const pills = ui.div(c).row().wFull().gap(4).wrapRows(4);
            for ([_]RoomFilter{ .all, .unread, .mentions, .direct, .encrypted }) |f| {
                if (design.filterPill(c, c.print("rf:{s}", .{@tagName(f)}), f.label(), self.room_filter == f, system)) {
                    self.room_filter = f;
                }
            }
            pills.end();
            controls.end();
        }
        design.hLine(c, tk.outline_variant);

        // Conversation list section header
        {
            const sec = ui.div(c).row().wFull().px(12).pt(8).pb(4).itemsCenter().justifyBetween();
            ui.text(c, "Conversations", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant });
            ui.text(c, c.print("{d}", .{rooms.len}), .{ .size = 11, .color = tk.on_surface_variant });
            sec.end();
        }

        // Conversation list
        ui.key(c, c.print("room-list:{d}", .{self.session_generation}));
        const list = ui.div(c).column().wFull().grow().scrollY().p(6).gap(2);
        self.trackScrollId(list.c.node(list.index).id);
        if (self.invites.view(c, system, self.worker.rooms.invites)) |choice| {
            self.invites.answered(choice, if (choice.accept)
                self.worker.joinRoom(.{ .room = choice.room_id })
            else
                self.worker.leaveRoom(choice.room_id));
            c.changed = true;
        }
        var count: usize = 0;
        for (rooms) |room| {
            if (space) |selected_space| if (!selected_space.contains(room.id)) continue;
            if (!matchesFilter(room, self.room_filter, self.query.text())) continue;
            count += 1;
            const current = std.mem.eql(u8, self.selected orelse "", room.id);
            ui.key(c, room.id);
            const row = ui.div(c).wFull().px(8).py(self.customization.density.rowPadY()).rounded(system.radius).clip().bg(if (current) tk.surface_high else tk.surface_low).hover(tk.surface_high).control();
            const draft_sub: ?Text = if (!current) blk: {
                const d = self.drafts.get(room.id) orelse break :blk null;
                const txt = std.mem.trim(u8, d.buffer.text(), " \t\r\n");
                break :blk if (txt.len > 0) c.print("[Draft] {s}", .{design.clip(txt)}) else null;
            } else null;
            const sub: ?Text = draft_sub orelse if (session == null) sampleSubtitle(room.id) else null;
            const ts: ?Text = if (session == null) sampleTimestamp(room.id) else null;
            design.roomRow(
                c,
                system,
                initial(room.title),
                room.title,
                sub,
                ts,
                room.notification_count,
                room.highlight_count,
                room.encrypted,
                false,
                false,
                current,
            );
            row.end();
            if (row.clicked()) {
                if (!current) self.queueSelect(room.id);
                self.show_room = true;
                self.main_view = .timeline;
                c.frameIn(0);
                c.changed = true;
            }
        }
        if (count == 0) {
            if (rooms.len > 0) {
                if (OnboardingEmpty.emptyFilter(c, system, "No matching rooms", "Adjust your search query or active filter pills.", "Clear filters")) {
                    self.query.set("");
                    self.room_filter = .all;
                    self.selectSpace(null);
                    c.changed = true;
                }
            } else if (self.worker.rooms.items.len == 0 and self.worker.isBusy() and !self.worker.ready) {
                const skel = ui.div(c).column().wFull().p(6).gap(6);
                ui.text(c, "Loading rooms…", .{ .size = 12, .color = c.theme.muted });
                design.skeletonRoomRow(c, "skel-0", system, 1.0);
                design.skeletonRoomRow(c, "skel-1", system, 0.72);
                design.skeletonRoomRow(c, "skel-2", system, 0.48);
                skel.end();
            } else {
                const empty = ui.div(c).column().wFull().p(16).itemsCenter().gap(6);
                design.icon(c, .inbox, 20, tk.on_surface_variant);
                ui.text(c, "No joined rooms", .{ .size = 12, .weight = .semibold, .color = system.theme.text });
                ui.text(c, "Join a space or start a direct message to populate your sidebar.", .{ .size = 11, .color = c.theme.muted, .wrap = true });
                empty.end();
            }
        }
        list.end();

        design.hLine(c, tk.outline_variant);
        // Sidebar footer with sync status, user ID, and sign-out / exit-preview
        {
            const footer = ui.div(c).column().wFull().px(12).py(8).gap(4).bg(tk.surface_lowest);
            {
                const top_row = ui.div(c).row().wFull().itemsCenter().gap(8);
                const sync_dot = if (self.worker.storage_failed or self.worker.offline) tk.@"error" else if (session == null) tk.on_surface_variant else if (self.worker.ready) tk.success else tk.info;
                ui.div(c).size(7, 7).roundedFull().bg(sync_dot).end();
                const sync_label = if (session == null) "Preview" else if (self.worker.storage_failed) "Storage unavailable" else if (self.worker.offline) "Offline" else if (self.reader.failed) "Showing cached messages" else if (self.worker.ready) "Synced" else "Syncing…";
                ui.text(c, sync_label, .{ .color = c.theme.muted, .size = 12, .truncate = .ellipsis });
                ui.spacer(c);
                if (compact) {
                    if (design.iconButton(c, "sb-spaces-m", .spaces, false, system, "Spaces")) self.main_view = .space_overview;
                    const diag_icon: design.Icon = if (self.worker.offline or self.worker.storage_failed) .cloud_off else .check_circle;
                    if (design.iconButton(c, "sb-diag-m", diag_icon, false, system, "Diagnostics")) self.main_view = .diagnostics;
                }
                if (design.link(c, if (session == null) "Exit preview" else "Sign out")) {
                    if (self.setup.blocksSignOut()) self.setStagedNotice("Wait until the key backup is set up.") else action = .sign_out;
                }
                top_row.end();
            }
            ui.text(c, user_id, .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            if (!compact) {
                const hint_row = ui.div(c).row().wFull().itemsCenter().justifyBetween().pt(2);
                ui.text(c, "Ctrl+Shift+P · Commands", .{ .size = 10, .color = tk.on_surface_variant });
                ui.text(c, design.presetBadge(preset.*), .{ .size = 10, .weight = .medium, .color = tk.on_surface_variant });
                hint_row.end();
            }
            footer.end();
        }
        if (compact) {
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        }
    }
    if (!compact) design.vLine(c, tk.outline_variant);

    // Secondary full-pane Stitch screens
    switch (self.main_view) {
        .home => {
            const h_act = OnboardingEmpty.welcome(
                c,
                system,
                user_id,
                total_mentions,
                rooms.len,
                !self.worker.offline,
                if (active) |r| r.title else null,
            );
            switch (h_act) {
                .open_spaces => self.main_view = .space_overview,
                .open_settings => self.main_view = .settings,
                .return_to_room => self.main_view = .timeline,
                .none => {},
            }
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        },
        .space_overview => {
            if (session == null and space != null) self.spaces.showPreview(space.?.id, &SpaceOverview.sample_directory);
            const s_act = self.spaces.view(c, system, .{
                .space = space,
                .rooms = rooms,
                .spaces = spaces,
                .status_notice = self.action_notice,
            });
            switch (s_act) {
                .back_to_timeline => self.main_view = .timeline,
                .open_room => |id| {
                    for (rooms) |r| {
                        if (std.mem.eql(u8, r.id, id)) {
                            self.queueSelect(r.id);
                            self.show_room = true;
                            break;
                        }
                    }
                    self.main_view = .timeline;
                },
                .open_space => |id| {
                    self.selectSpace(id);
                    c.changed = true;
                },
                // The preview has no server.
                .submit => |request| if (session != null) {
                    self.spaces.submitted(request, self.worker.submit(request));
                    switch (request) {
                        .join_room => self.setNotice("Joining room…"),
                        .create_room => self.setNotice("Creating…"),
                        else => {},
                    }
                    c.changed = true;
                },
                .none => {},
            }
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        },
        .media_files => {
            const mf_act = self.media.viewFull(
                c,
                system,
                if (active) |r| r.title else "Workspace",
                self.media_reader.messages.items,
                &self.image_cache,
                session == null,
                self.action_notice,
            );
            switch (mf_act) {
                .back => self.main_view = .timeline,
                .fetch => |f| {
                    _ = self.requestFetchMedia(f.source, f.content_type, f.label);
                    c.changed = true;
                },
                .save => |sv| {
                    self.openSaveDialogAndSave(sv.source, sv.filename);
                    c.changed = true;
                },
                .show => |content| self.picture_viewer.open(c, content, self.selected),
                .none => {},
            }
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        },
        .diagnostics => {
            const d_act = ConnectionStates.view(c, system, .{
                .offline = self.worker.offline,
                .storage_failed = self.worker.storage_failed,
                .syncing = self.worker.isBusy(),
                .ready = self.worker.ready,
                .reader_failed = self.reader.failed,
                .loading_older = self.reader.loading_older or self.backfill_action_id != null,
                .room_count = rooms.len,
                .is_preview = session == null,
                .messages = if (session != null) self.reader.messages.items else &.{},
                .room_title = if (active) |r| r.title else null,
                .crypto_status = self.worker.crypto.getStatus(),
                .outbox_failure = self.worker.outbox_failure,
            });
            switch (d_act) {
                .retry => {
                    self.worker.retry();
                    self.reader.dirty = true;
                    c.changed = true;
                },
                .back_to_timeline => self.main_view = .timeline,
                .none => {},
            }
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        },
        .search => {
            const found = self.search.view(c, system, .{
                .io = io,
                .worker = &self.worker,
                .rooms = rooms,
                .room = active,
                .signed_in = session != null,
            });
            self.trackEditId(self.search.query.last_id);
            switch (found) {
                .none => {},
                .close => self.closeSearch(c),
                .open => |hit| {
                    for (rooms) |r| {
                        if (!std.mem.eql(u8, r.id, hit.room_id)) continue;
                        self.search.startJump(hit.room_id, hit.event_id);
                        if (!std.mem.eql(u8, self.selected orelse "", r.id)) self.queueSelect(r.id);
                        self.show_room = true;
                        self.main_view = .timeline;
                        c.frameIn(0);
                        break;
                    } else self.setNotice("You are no longer in that room.");
                    c.changed = true;
                },
            }
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        },
        .moderation => {
            if (active) |room| {
                if (self.moderation.viewFull(c, system, &self.avatars, room, user_id)) {
                    self.main_view = .timeline;
                    c.changed = true;
                }
            } else {
                self.main_view = .timeline;
            }
            if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
            if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
            return action;
        },
        .timeline => {},
        .settings => unreachable,
    }

    // C. Main Timeline Region (keyed identically across compact/desktop resize for scroll ID stability)
    ui.key(c, "ws-chat");
    const chat = ui.div(c).column().grow().hFull().clip();
    if (session != null and active != null) {
        const covered = self.picture_viewer.shown != null or self.moderation.member != null;
        if (!covered) c.acceptDrop(chat.index);
        if (!covered and !self.quick_switcher_open and !self.command_palette_open) self.takePaste(c, io);
        if (if (covered) null else c.dropAt(chat.index)) |drop| {
            if (drop.urls.len > 0) {
                if (ImageCache.pathFromDropUrl(gpa, drop.urls[0]) catch null) |local_path| {
                    defer gpa.free(local_path);
                    _ = self.stageAttachment(io, local_path);
                } else {
                    self.setStagedNotice("Drop a local file to attach it.");
                }
            } else {
                self.setStagedNotice("Drop a local file to attach it.");
            }
        }
    }
    defer {
        chat.end();
        if (!compact and self.side_panel_open and active != null) {
            self.viewSidePanel(c, io, system, active.?, user_id, session == null);
        }
        // After the timeline and the thread panel, which both can ask for it.
        if (self.message_actions.forward != null and !self.quick_switcher_open) {
            self.quick_switcher_open = true;
            self.overlay_query.set("");
            self.overlay_query.focus();
            c.changed = true;
        }
        if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
        if (self.command_palette_open) self.viewCommandPalette(c, system, preset);
    }

    const room = active orelse {
        const empty = ui.div(c).sizeFull().center();
        ui.text(c, "Your conversations will appear here", .{ .color = c.theme.muted });
        empty.end();
        return action;
    };

    // Room Header (48px unified Stitch navbar)
    {
        const header = ui.div(c).row().wFull().h(48).itemsCenter().gap(if (compact) 8 else 12).px(if (compact) 12 else 16).bg(tk.surface_lowest);
        if (compact and design.link(c, "Rooms")) self.show_room = false;
        {
            const title_grp = ui.div(c).row().itemsCenter().gap(8);
            design.icon(c, if (room.encrypted) .lock else .tag, 16, if (room.encrypted) tk.success else tk.on_surface_variant);
            ui.text(c, room.title, .{ .weight = .semibold, .size = sysFont(system, 14), .truncate = if (compact) .ellipsis else .none });
            title_grp.end();
        }
        const crypto_status = self.worker.crypto.getStatus();
        const can_send_encrypted = Inbox.Crypto.enabled and crypto_status == .ready;
        const room_status = if (session == null) (sampleTopic(room.id) orelse "Preview") else if (room.encrypted) (if (can_send_encrypted) "Encrypted · E2EE" else "Encrypted · Read only") else "Unencrypted";
        if (!compact) {
            ui.div(c).w(1).h(16).bg(tk.surface_highest).end();
            const topic_wrap = ui.div(c).row().grow().itemsCenter().clip();
            ui.text(c, room_status, .{ .size = 12, .color = if (session != null and room.encrypted) tk.success else tk.on_surface_variant, .truncate = .ellipsis });
            topic_wrap.end();

            // Presence / status pill + action icons matching Stitch Main Workspace
            {
                const right = ui.div(c).row().itemsCenter().gap(4);
                {
                    const status_grp = ui.div(c).row().px(8).py(4).itemsCenter().gap(6);
                    const dot_col = if (self.worker.offline or self.worker.storage_failed) tk.warning else tk.success;
                    ui.div(c).size(6, 6).roundedFull().bg(dot_col).end();
                    const metric = if (session == null)
                        "14 · 6 online"
                    else if (self.worker.offline)
                        "Offline"
                    else if (room.joined_member_count > 0)
                        c.print("{d} {s}", .{ room.joined_member_count, if (room.joined_member_count == 1) "member" else "members" })
                    else
                        "Online";
                    ui.text(c, metric, .{ .size = 11, .color = tk.on_surface_variant });
                    status_grp.end();
                }
                if (design.iconButton(c, "hdr-search", .search, false, system, "Search messages (Ctrl+F)")) {
                    self.openSearch(c);
                }
                if (design.iconButton(c, "hdr-threads", .forum, self.side_panel_open and self.side_panel_tab == .threads, system, "Threads")) {
                    if (self.side_panel_open and self.side_panel_tab == .threads) {
                        self.side_panel_open = false;
                    } else {
                        self.side_panel_open = true;
                        self.side_panel_tab = .threads;
                    }
                }
                if (design.iconButton(c, "hdr-pinned", .pin, self.side_panel_open and self.side_panel_tab == .pinned, system, "Pinned messages")) {
                    if (self.side_panel_open and self.side_panel_tab == .pinned) {
                        self.side_panel_open = false;
                    } else {
                        self.side_panel_open = true;
                        self.side_panel_tab = .pinned;
                    }
                }
                if (design.iconButton(c, "hdr-panel", .panel_right, self.side_panel_open, system, "Toggle contextual side panel")) {
                    self.side_panel_open = !self.side_panel_open;
                }
                right.end();
            }
        } else {
            ui.spacer(c);
            const right = ui.div(c).row().itemsCenter().gap(4);
            if (design.iconButton(c, "hdr-theme-m", .contrast, false, system, "Cycle theme")) {
                preset.* = (preset.* + 1) % design.presets.len;
                c.changed = true;
            }
            if (design.iconButton(c, "hdr-search-m", .search, self.quick_switcher_open, system, "Quick switcher")) {
                self.quick_switcher_open = !self.quick_switcher_open;
                if (self.quick_switcher_open) {
                    self.overlay_query.set("");
                    self.overlay_query.focus();
                }
            }
            if (design.iconButton(c, "hdr-settings-m", .settings, false, system, "Settings")) {
                self.main_view = .settings;
            }
            right.end();
        }
        header.end();
    }
    design.hLine(c, tk.outline_variant);

    if (self.reader.failed) {
        if (design.statusBanner(c, system, .warning, "Could not refresh messages", "Reload", .warning)) {
            self.reader.dirty = true;
            c.changed = true;
        }
    }

    var messages: []const Inbox.Message = if (session != null) self.reader.messages.items else if (std.mem.eql(u8, room.id, "design")) &sample_messages else &.{.{ .sender = "@morgan:example.org", .time = "10:24", .body = "Encrypted message" }};
    if (session != null) self.maybeSendReadReceipt(c, io, room.id, messages);
    if (session) |s| {
        const ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
        self.message_actions.env = .{
            .io = io,
            .worker = &self.worker,
            .room = room.id,
            .me = s.user_id,
            .can_send = !room.encrypted or ready,
            .members = room.members,
            .avatars = &self.avatars,
            .messages = messages,
            .compact = compact,
            .can_redact_others = if (self.moderation.state()) |found| found.redact_others != .denied else false,
            .can_pin = if (self.moderation.state()) |found| found.pin != .denied else false,
            .pinned = room.pinned_event_ids,
            .generation = self.session_generation,
            .seen_edit_ids = &self.seen_edit_ids,
        };
        self.message_actions.update();
        messages = self.message_actions.project(c.alloc());
        messages = self.echoes.messages(c.alloc(), room.id, s.user_id, self.worker.offline, messages, self.reader.finished);
        self.shown_messages = messages;
        self.message_actions.env.?.shown = messages;
        if (!compact and self.side_panel_open and self.side_panel_tab == .threads) self.message_actions.env.?.open_root = self.active_thread_root;
        // A mode of the thread panel ends with the panel.
        if (self.message_actions.panel_root) |thread| {
            if (!std.mem.eql(u8, self.message_actions.env.?.open_root orelse "", thread)) self.message_actions.cancel();
        }
    }
    if (session != null) switch (self.search.step(.{
        .room_id = room.id,
        .reader = &self.reader,
        .worker = &self.worker,
        .backfill = &self.backfill_action_id,
    })) {
        .wait => {},
        .open_thread => |thread| if (!compact) {
            self.setActiveThreadRoot(thread);
            self.side_panel_open = true;
            self.side_panel_tab = .threads;
        },
        .too_old => self.setStagedNotice("This message is too old to jump to."),
    };
    self.viewTimeline(c, io, room, messages, session != null, if (session) |s| s.user_id else null);

    if (self.message_actions.open_user) |user| {
        self.message_actions.open_user = null;
        defer gpa.free(user);
        self.moderation.open(c, user);
    }
    if (self.message_actions.open_thread) |thread| {
        self.message_actions.open_thread = null;
        defer gpa.free(thread);
        self.setActiveThreadRoot(thread);
        self.side_panel_open = true;
        self.side_panel_tab = .threads;
        if (self.threadDraft(room.id, thread)) |entry| entry.draft.buffer.focus() else |_| {}
        c.changed = true;
    }
    design.hLine(c, tk.outline_variant);

    // Drag-over affordance bar when dragging files onto the live chat pane
    if (session != null) {
        if (c.input.drag_over) |drag_pt| {
            if (c.rects.get(chat.c.node(chat.index).id)) |r| {
                if (r.contains(drag_pt)) {
                    const drop_bar = ui.div(c).row().wFull().px(18).py(6).itemsCenter().gap(8).bg(tk.primary_container);
                    design.icon(c, .paperclip, 14, tk.on_primary_container);
                    ui.text(c, "Drop file to attach", .{ .size = 12, .weight = .medium, .color = tk.on_primary_container });
                    drop_bar.end();
                }
            }
        }
    }

    // Composer Bar
    ui.key(c, "ws-composer");
    const composer = ui.div(c).column().wFull().px(if (compact) 12 else 18).py(10).gap(6).bg(tk.surface_low);
    defer composer.end();
    const crypto_status = self.worker.crypto.getStatus();
    const can_send_encrypted = Inbox.Crypto.enabled and crypto_status == .ready;

    // Live typing indicator line above composer
    if (session != null and self.settings.show_typing) {
        const typers = self.worker.roomTyping(room.id);
        if (typers.len == 1) {
            ui.text(c, c.print("{s} is typing...", .{typers[0]}), .{ .size = 11, .color = tk.on_surface_variant });
        } else if (typers.len > 1) {
            ui.text(c, c.print("{d} people are typing...", .{typers.len}), .{ .size = 11, .color = tk.on_surface_variant });
        }
    }

    // Active / failed media transfer progress bar
    if (session != null) {
        self.renderTransferBar(c, io, system, false);
    }

    self.message_actions.failures(c, system);

    if (session == null) {
        ui.text(c, if (room.encrypted) "Encrypted rooms are read-only until E2EE is available" else "Preview mode. Sign in to send messages.", .{ .size = 12, .color = c.theme.muted, .wrap = true });
    } else if (room.encrypted and !can_send_encrypted) {
        if (self.staged_attachment) |att| {
            var size_buf: [32]u8 = undefined;
            const size_str = MediaFiles.formatBytes(&size_buf, att.size);
            const bar = ui.div(c).row().wFull().px(10).py(6).itemsCenter().gap(8).rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            design.icon(c, .paperclip, 14, tk.warning);
            ui.text(c, c.print("{s} ({s}, {s})", .{ att.filename, @tagName(att.msgtype), size_str }), .{ .size = 12, .truncate = .ellipsis });
            ui.spacer(c);
            if (ui.button(c, "Remove", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                self.clearStagedAttachment();
                c.changed = true;
            }
            bar.end();
        }
        if (self.staged_notice) |msg| {
            ui.text(c, msg, .{ .size = 11, .color = tk.warning, .wrap = true });
        }
        if (!Inbox.Crypto.enabled) {
            ui.text(c, "Encrypted rooms are read-only until E2EE is available", .{ .size = 12, .color = c.theme.muted, .wrap = true });
        } else if (crypto_status == .locked) {
            const lock_row = ui.div(c).row().wFull().itemsCenter().gap(10);
            ui.text(c, "Keyring locked. Unlock your secret store to send encrypted messages.", .{ .size = 12, .color = tk.warning, .wrap = true });
            if (design.link(c, "Retry")) {
                self.worker.retry();
                c.changed = true;
            }
            lock_row.end();
        } else if (crypto_status == .closed) {
            ui.text(c, "Opening encryption store…", .{ .size = 12, .color = c.theme.muted });
        } else {
            ui.text(c, "Encryption store unavailable. Encrypted rooms stay read-only.", .{ .size = 12, .color = tk.@"error", .wrap = true });
        }
    } else if (self.draftEntryAlloc(room.id) catch null) |draft| {
        if (self.worker.storage_failed) {
            ui.text(c, "Local storage unavailable. Messages cannot be queued.", .{ .size = 12, .color = tk.@"error" });
        } else if (self.send_error) {
            ui.text(c, "Could not queue message. Check your text and try again.", .{ .size = 12, .color = tk.@"error" });
        } else if (self.staged_notice) |msg| {
            ui.text(c, msg, .{ .size = 11, .color = tk.warning, .wrap = true });
        }

        if (self.staged_attachment) |*staged| {
            if (staged.poll()) c.animating = true;
            const att = staged.*;
            var size_buf: [32]u8 = undefined;
            const size_str = MediaFiles.formatBytes(&size_buf, att.size);
            ui.key(c, "ws-staged-attachment");
            const att_bar = ui.div(c).row().wFull().px(10).py(6).itemsCenter().gap(8).rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const picture_key = c.print("staged:{d}", .{att.id});
            const picture_size = if (att.preview()) |bytes| ui.imageSize(c, picture_key, bytes) else null;
            if (picture_size) |size| {
                if (!att.converted) {
                    staged.width = @trunc(size.w);
                    staged.height = @trunc(size.h);
                }
                _ = ui.image(c, .{ .key = picture_key, .bytes = att.preview().?, .box = ImageCache.fittedBox(@trunc(size.w), @trunc(size.h), 120, 72), .radius = design.radii.sm });
            } else design.icon(c, if (att.msgtype == .image or att.msgtype == .video) .image else .file_text, 14, tk.on_surface_variant);
            ui.text(c, att.filename, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
            design.statusChip(c, system, @tagName(att.msgtype), .neutral);
            ui.text(c, c.print("{s} · {s}", .{ att.content_type, size_str }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
            ui.spacer(c);
            if (ui.button(c, "Remove", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                self.clearStagedAttachment();
                self.setStagedNotice(null);
                c.changed = true;
            }
            att_bar.end();
        }

        self.message_actions.banner(c, system);
        const moded = self.message_actions.active();
        const field_text = self.message_actions.buffer(&draft.buffer);
        const editing = field_text != &draft.buffer;
        self.message_actions.takeFocus(field_text);
        // Typing with nothing else in use writes to the room, from the first letter on. Space presses
        // a focused button.
        if (field_text.last_id != 0 and !c.focus_is_text and self.message_actions.menu == null and self.moderation.member == null and self.moderation.confirm == .none and !self.quick_switcher_open and !self.command_palette_open and
            c.input.chars.len > 0 and c.input.chars[0] > ' ' and !c.input.ctrl and !c.input.cmd and !c.input.alt)
        {
            c.focus = field_text.last_id;
        }
        self.message_actions.mentions.view(c, system, room.members, session.?.user_id, field_text);
        var field: ui.TextFieldResult = undefined;
        var clicked = false;
        if (compact) {
            ui.key(c, "ws-composer-bar");
            const bar = ui.div(c).row().wFull().p(6).itemsCenter().gap(6).rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            if (design.iconButton(c, "cmp-attach", .paperclip, self.staged_attachment != null, system, "Attach file")) {
                self.openAttachDialog(io);
                c.changed = true;
            }
            ui.key(c, c.print("composer:{d}:{s}:{s}", .{ self.session_generation, room.id, if (editing) self.message_actions.mode.edit.edit.event_id else "" }));
            field = design.composer(c, system, field_text, if (self.staged_attachment != null) "Add a caption (optional)" else "Write a message", system.control);
            clicked = ui.button(c, if (editing) "Save" else "Send", .{ .variant = .primary, .size = system.control, .focusable = true }).clicked;
            bar.end();
        } else {
            ui.key(c, "ws-composer-bar");
            const card = ui.div(c).column().wFull().rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            {
                const top = ui.div(c).wFull().p(8);
                ui.key(c, c.print("composer:{d}:{s}:{s}", .{ self.session_generation, room.id, if (editing) self.message_actions.mode.edit.edit.event_id else "" }));
                field = design.composer(c, system, field_text, if (self.staged_attachment != null) "Add a caption (optional)" else "Write a message", system.control);
                top.end();
            }
            design.hLine(c, tk.outline_variant);
            {
                const tools = ui.div(c).row().wFull().px(8).py(6).itemsCenter().justifyBetween().gap(8);
                const left_tools = ui.div(c).row().itemsCenter().gap(4);
                if (design.iconButton(c, "cmp-attach", .paperclip, self.staged_attachment != null, system, "Attach file")) {
                    self.openAttachDialog(io);
                    c.changed = true;
                }
                if (design.iconButton(c, "cmp-code", .code, false, system, "Insert code block")) {
                    const existing = field_text.text();
                    const fenced = if (existing.len == 0)
                        "```\n\n```"
                    else
                        c.print("{s}\n```\n\n```", .{existing});
                    field_text.set(fenced);
                    // On the empty line between the fences.
                    field_text.want_caret = fenced.len - "\n```".len;
                    field_text.focus();
                    c.changed = true;
                }
                if (c.size.w >= 980) {
                    ui.text(c, "Markdown formatting", .{ .size = 11, .color = tk.on_surface_variant });
                }
                left_tools.end();
                const right_tools = ui.div(c).row().itemsCenter().gap(8);
                if (!editing and std.mem.trim(u8, draft.buffer.text(), " \t\r\n").len > 0) {
                    ui.text(c, "Draft", .{ .size = 11, .color = tk.on_surface_variant });
                }
                clicked = ui.button(c, if (editing) "Save" else "Send", .{ .variant = .primary, .size = system.control, .focusable = true }).clicked;
                right_tools.end();
                tools.end();
            }
            card.end();
        }
        self.message_actions.afterField(c, field, field_text);
        self.updateLocalTyping(io, room.id, draft.buffer.text());
        if (field.submitted or clicked) {
            const text = field_text.text();
            // `moded` is from before the field, which can start an edit.
            if (moded) {
                if (self.staged_attachment != null) {
                    self.setStagedNotice("Remove the attachment to send a reply or an edit.");
                } else {
                    self.message_actions.submit(&draft.buffer);
                    self.follow_sent = !editing;
                    self.clearLocalTyping(room.id);
                }
                c.changed = true;
            } else if (self.staged_attachment != null) {
                if (self.sendStagedAttachment(room, text) != null) {
                    draft.buffer.set("");
                    self.clearLocalTyping(room.id);
                    self.send_error = false;
                }
                c.changed = true;
            } else if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
                self.send_error = !self.echoes.send(io, &self.worker, room.id, text);
                if (!self.send_error) {
                    draft.buffer.set("");
                    self.clearLocalTyping(room.id);
                    self.follow_sent = true;
                    self.setStagedNotice(null);
                }
                c.changed = true;
            }
        }
    }
    return action;
}

fn maybeSendReadReceipt(self: *Workspace, c: *ui.Context, io: std.Io, room_id: Text, messages: []const Inbox.Message) void {
    // A message is not read while the window is in the background.
    if (!c.input.window_active) return;
    if (!self.settings.send_read_receipts or self.worker.offline or self.worker.storage_failed or !self.worker.ready) return;
    var latest_eid: ?Text = null;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].delivery == .synced) {
            if (messages[i].event_id) |eid| {
                latest_eid = eid;
                break;
            }
        }
    }
    const eid = latest_eid orelse return;
    if (self.last_receipts.get(room_id)) |sent| {
        if (std.mem.eql(u8, sent, eid)) return;
    }
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const same_pending = blk: {
        const pr = self.pending_receipt_room orelse break :blk false;
        const pe = self.pending_receipt_event orelse break :blk false;
        break :blk std.mem.eql(u8, pr, room_id) and std.mem.eql(u8, pe, eid);
    };
    if (!same_pending) {
        if (self.pending_receipt_room) |old| gpa.free(old);
        if (self.pending_receipt_event) |old| gpa.free(old);
        self.pending_receipt_room = gpa.dupe(u8, room_id) catch null;
        self.pending_receipt_event = gpa.dupe(u8, eid) catch null;
        self.pending_receipt_since_ms = now_ms;
        c.frameIn(0.4);
        return;
    }
    if (now_ms - self.pending_receipt_since_ms < 350) {
        c.frameIn(0.1);
        return;
    }
    if (self.pending_receipt_room) |old| {
        gpa.free(old);
        self.pending_receipt_room = null;
    }
    if (self.pending_receipt_event) |old| {
        gpa.free(old);
        self.pending_receipt_event = null;
    }
    const aid = self.worker.setReadMarkers(.{
        .room_id = room_id,
        .fully_read = eid,
        .read = eid,
    }) orelse return;
    self.submitSilentAction(aid);
    const eid_copy = gpa.dupe(u8, eid) catch return;
    if (self.last_receipts.getPtr(room_id)) |slot| {
        gpa.free(slot.*);
        slot.* = eid_copy;
    } else {
        const rid_copy = gpa.dupe(u8, room_id) catch {
            gpa.free(eid_copy);
            return;
        };
        self.last_receipts.put(gpa, rid_copy, eid_copy) catch {
            gpa.free(rid_copy);
            gpa.free(eid_copy);
        };
    }
}

fn clearLocalTyping(self: *Workspace, room_id: Text) void {
    if (!self.typing_sent_active) return;
    self.submitSilentAction(self.worker.setTyping(room_id, false));
    self.typing_sent_active = false;
    self.typing_last_hash = 0;
    if (self.typing_sent_room) |old| {
        gpa.free(old);
        self.typing_sent_room = null;
    }
}

fn updateLocalTyping(self: *Workspace, io: std.Io, room_id: Text, text: Text) void {
    const h = std.hash.Wyhash.hash(0, text);
    const same_room = if (self.typing_observed_room) |obs| std.mem.eql(u8, obs, room_id) else false;
    if (!same_room) {
        if (self.typing_observed_room) |old| gpa.free(old);
        self.typing_observed_room = gpa.dupe(u8, room_id) catch null;
        self.typing_last_hash = h;
        return;
    }
    if (!self.settings.show_typing or self.worker.offline or self.worker.storage_failed or !self.worker.ready) {
        self.clearLocalTyping(room_id);
        return;
    }
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const has_text = std.mem.trim(u8, text, " \t\r\n").len > 0;
    if (!has_text) {
        self.clearLocalTyping(room_id);
        return;
    }
    if (h != self.typing_last_hash) {
        self.typing_last_hash = h;
        self.typing_last_edit_ms = now_ms;
        if (!self.typing_sent_active or (now_ms - self.typing_last_sent_ms) > 10_000) {
            if (self.typing_sent_room) |old| gpa.free(old);
            self.typing_sent_room = gpa.dupe(u8, room_id) catch null;
            self.submitSilentAction(self.worker.setTyping(room_id, true));
            self.typing_sent_active = true;
            self.typing_last_sent_ms = now_ms;
        }
    } else if (self.typing_sent_active and (now_ms - self.typing_last_edit_ms) > 4_000) {
        self.clearLocalTyping(room_id);
    }
}

fn renderTransferBar(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, compact_panel: bool) void {
    const tk = sys.tokens;
    var i: usize = 0;
    while (i < self.transfers.items.len) {
        const t = &self.transfers.items[i];
        if (t.state == .done or t.quiet) {
            i += 1;
            continue;
        }
        ui.key(c, c.print("{s}:{d}", .{ if (compact_panel) "panel-xfer" else "xfer", t.id }));
        const box = ui.div(c).row().wFull().px(8).py(5).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        const kind_label = switch (t.kind) {
            .upload => "Uploading",
            .download => "Downloading",
            .thumbnail => "Loading preview",
            .save => "Saving",
        };
        if (t.state == .active) {
            if (self.worker.media.progress(t.id)) |prog| {
                var a_buf: [32]u8 = undefined;
                const done_str = MediaFiles.formatBytes(&a_buf, prog.bytes_transferred);
                if (prog.total_bytes) |tot| {
                    var b_buf: [32]u8 = undefined;
                    const tot_str = MediaFiles.formatBytes(&b_buf, tot);
                    const frac: f32 = if (tot > 0) @min(1.0, @as(f32, @floatFromInt(prog.bytes_transferred)) / @as(f32, @floatFromInt(tot))) else 0;
                    const col = ui.div(c).column().grow().gap(3);
                    ui.text(c, c.print("{s} {s} ({s} / {s})", .{ kind_label, t.label, done_str, tot_str }), .{ .size = 11, .truncate = .ellipsis });
                    ui.progress(c, frac, .fill);
                    col.end();
                } else {
                    ui.text(c, c.print("{s} {s} ({s})", .{ kind_label, t.label, done_str }), .{ .size = 11, .truncate = .ellipsis });
                    ui.spacer(c);
                }
            } else {
                ui.text(c, c.print("{s} {s}...", .{ kind_label, t.label }), .{ .size = 11, .truncate = .ellipsis });
                ui.spacer(c);
            }
            if (ui.button(c, "Cancel", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                _ = self.worker.cancelAction(io, t.id);
                c.changed = true;
            }
            box.end();
            i += 1;
        } else {
            const fail_name = if (t.failure) |f| @tagName(f) else if (t.state == .canceled) "canceled" else "failed";
            ui.text(c, c.print("{s}: {s}", .{ t.label, fail_name }), .{ .size = 11, .color = if (t.state == .canceled) tk.on_surface_variant else tk.@"error", .truncate = .ellipsis });
            ui.spacer(c);
            if (!compact_panel or t.failed_action != null) {
                if (t.failed_action) |failed| {
                    if (ui.button(c, "Retry", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                        if (self.worker.retryAction(failed)) {
                            t.failed_action = null;
                            t.state = .active;
                            t.failure = null;
                            c.changed = true;
                        }
                    }
                }
            }
            if (ui.button(c, "Dismiss", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                var removed = self.transfers.orderedRemove(i);
                removed.deinit();
                box.end();
                c.changed = true;
                continue;
            }
            box.end();
            i += 1;
        }
    }
}

fn renderMessageContent(
    self: *Workspace,
    c: *ui.Context,
    sys: design.System,
    io: std.Io,
    room_id: Text,
    m: Inbox.Message,
    body_size: f32,
    grouped: bool,
) void {
    const tk = sys.tokens;
    if (m.reply_to) |rep| {
        const q = ui.div(c).row().wFull().maxW(520).px(8).py(4).gap(6).itemsCenter().rounded(design.radii.sm).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
        ui.text(c, rep.sender orelse "Reply", .{ .size = 11, .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.text(c, rep.body orelse "Earlier message", .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
        q.end();
    }
    if (m.redacted) {
        ui.text(c, m.body, .{ .size = body_size, .color = tk.on_surface_variant, .wrap = true });
    } else {
        // Muted until the server has it.
        MessageText.selectable(c, sys, m.body, .{ .size = body_size, .color = if (m.delivery == .pending) tk.on_surface_variant else null }, 4);
        if (grouped and m.edited) {
            ui.text(c, "(edited)", .{ .size = 11, .color = tk.on_surface_variant });
        }
    }
    if (m.media) |media_content| self.renderMediaAttachment(c, sys, io, room_id, media_content);
    self.message_actions.pills(c, sys, m);
    self.message_actions.bar(c, m);
    if (m.thread_reply_count > 0) {
        if (m.event_id) |eid| {
            const trow = ui.div(c).row().itemsCenter().gap(6);
            design.icon(c, .forum, 13, tk.on_surface_variant);
            if (ui.button(c, c.print("{d} {s}", .{ m.thread_reply_count, if (m.thread_reply_count == 1) "reply" else "replies" }), .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                self.setActiveThreadRoot(eid);
                self.side_panel_open = true;
                self.side_panel_tab = .threads;
                c.changed = true;
            }
            trow.end();
        }
    } else if (m.thread_root_id) |root_id| {
        const trow = ui.div(c).row().itemsCenter().gap(6);
        design.icon(c, .forum, 13, tk.on_surface_variant);
        if (ui.button(c, "View thread", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
            self.setActiveThreadRoot(root_id);
            self.side_panel_open = true;
            self.side_panel_tab = .threads;
            c.changed = true;
        }
        trow.end();
    }
}

fn renderMediaAttachment(self: *Workspace, c: *ui.Context, sys: design.System, io: std.Io, room_id: Text, content: matrix.media_events.MediaContent) void {
    _ = room_id;
    const tk = sys.tokens;
    var size_buf: [32]u8 = undefined;
    const size_str = MediaFiles.formatBytes(&size_buf, if (content.info) |info| info.size else null);
    const label = content.filename orelse content.body;
    const mime = if (content.info) |info| info.mimetype orelse @tagName(content.msgtype) else @tagName(content.msgtype);
    var key_buf: [256]u8 = undefined;
    const is_image = ImageCache.isSupportedImageContent(content);
    const cache_key = if (is_image) ImageCache.sourceKey(&key_buf, content.source) else null;
    const cached_bytes = if (cache_key) |k| self.image_cache.peek(k) else null;
    const active_id = if (cache_key) |k| self.hasActiveTransferForKey(k) else null;

    if (is_image) {
        // The picture knows its size better than its sender.
        const real = if (cached_bytes) |bytes| ui.imageSize(c, cache_key.?, bytes) else null;
        const largest = sys.chat.pictureBox();
        const box = if (real) |size|
            ImageCache.fittedBox(@trunc(size.w), @trunc(size.h), largest.w, largest.h)
        else
            ImageCache.fittedBox(if (content.info) |info| info.w else null, if (content.info) |info| info.h else null, largest.w, largest.h);
        const wrap = ui.div(c).column().gap(4).maxW(@max(box.w, 220));
        // As of the last frame.
        const in_view = if (c.rects.get(c.node(wrap.index).id)) |r| r.y < c.size.h and r.y + r.h > 0 else false;
        // All messages are drawn, so only those in view count as used.
        if (in_view) _ = self.image_cache.get(cache_key.?);
        if (cached_bytes) |bytes| {
            if (real != null) {
                const picture = PictureViewer.button(c, label);
                _ = ui.image(c, .{ .key = cache_key.?, .bytes = bytes, .box = box, .radius = design.radii.sm });
                picture.end();
                if (picture.clicked()) self.picture_viewer.open(c, content, self.selected);
            } else {
                const fallback = ui.div(c).size(@max(box.w, 140), @max(box.h, 72)).p(6).rounded(design.radii.sm).bg(tk.surface_low).border(tk.outline_variant).borderW(1).center();
                ui.text(c, "Cannot show this picture. Save it to open it elsewhere.", .{ .size = 11, .color = tk.on_surface_variant, .wrap = true });
                fallback.end();
            }
        } else {
            // Room for the button in the place of a small picture.
            const placeholder = ui.div(c).size(@max(box.w, 140), @max(box.h, 72)).rounded(design.radii.sm).bg(tk.surface_low).border(tk.outline_variant).borderW(1).center().gap(6).column();
            if (!in_view) {
                const hash = std.hash.Wyhash.hash(0, cache_key.?);
                if (self.auto_fetched.get(hash) orelse false) _ = self.auto_fetched.remove(hash);
            } else if (sys.chat.auto_pictures and active_id == null) self.autoFetch(content, cache_key.?, label);
            design.icon(c, if (content.source == .encrypted) .lock else .image, 20, if (content.source == .encrypted) tk.success else tk.on_surface_variant);
            if (active_id) |tid| {
                if (self.worker.media.progress(tid)) |prog| {
                    var p_buf: [32]u8 = undefined;
                    ui.text(c, c.print("{s}", .{MediaFiles.formatBytes(&p_buf, prog.bytes_transferred)}), .{ .size = 11, .color = tk.on_surface_variant });
                } else {
                    ui.text(c, "Loading preview...", .{ .size = 11, .color = tk.on_surface_variant });
                }
                if (ui.button(c, "Cancel", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    _ = self.worker.cancelAction(io, tid);
                    c.changed = true;
                }
            } else {
                if (ui.button(c, "Load preview", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
                    _ = self.requestFetchMedia(content.source, if (content.info) |info| info.mimetype else null, label);
                    c.changed = true;
                }
            }
            placeholder.end();
        }
        const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
        ui.text(c, c.print("{s} · {s} · {s}", .{ label, mime, size_str }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.spacer(c);
        if (content.source == .encrypted) design.statusChip(c, sys, "E2EE", .success);
        if (ui.button(c, "Save as...", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
            self.openSaveDialogAndSave(content.source, label);
            c.changed = true;
        }
        foot.end();
        wrap.end();
        return;
    }

    const kind_icon: design.Icon = if (content.source == .encrypted) .lock else if (content.msgtype == .image or content.msgtype == .video) .image else .file_text;
    const card = ui.div(c).row().wFull().maxW(380).p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    const ico = ui.div(c).size(30, 30).rounded(design.radii.sm).bg(tk.surface_high).center();
    design.icon(c, kind_icon, 15, if (content.source == .encrypted) tk.success else tk.on_surface_variant);
    ico.end();
    const meta = ui.div(c).column().grow().gap(2);
    ui.text(c, label, .{ .size = 12, .weight = .semibold, .truncate = .ellipsis });
    ui.text(c, c.print("{s} · {s}", .{ mime, size_str }), .{ .size = 11, .color = tk.on_surface_variant, .truncate = .ellipsis });
    meta.end();
    if (content.source == .encrypted) design.statusChip(c, sys, "E2EE", .success);
    if (ui.button(c, "Save as...", .{ .variant = .ghost, .size = 11, .focusable = true }).clicked) {
        self.openSaveDialogAndSave(content.source, label);
        c.changed = true;
    }
    card.end();
}

fn sysFont(system: design.System, base: f32) f32 {
    return system.scaleFont(base);
}

fn sampleTopic(id: Text) ?Text {
    if (std.mem.eql(u8, id, "design")) return "UI refinements, component feedback, and layout critiques";
    if (std.mem.eql(u8, id, "dev")) return "Encrypted desktop client engineering and architecture notes";
    if (std.mem.eql(u8, id, "m")) return "Direct conversation";
    if (std.mem.eql(u8, id, "general")) return "Team coordination, weekly milestones, and workspace updates";
    if (std.mem.eql(u8, id, "docs")) return "Guides, release notes, and specification reviews";
    return null;
}

fn sampleSubtitle(id: Text) ?Text {
    if (std.mem.eql(u8, id, "design")) return "Compare both versions at review";
    if (std.mem.eql(u8, id, "dev")) return "Encrypted room · Read only";
    if (std.mem.eql(u8, id, "m")) return "Sent the layout spec";
    if (std.mem.eql(u8, id, "general")) return "Updated Q4 milestones";
    if (std.mem.eql(u8, id, "docs")) return "Release notes draft ready";
    return null;
}

fn sampleTimestamp(id: Text) ?Text {
    if (std.mem.eql(u8, id, "design")) return "00:32";
    if (std.mem.eql(u8, id, "dev")) return "10:24";
    if (std.mem.eql(u8, id, "m")) return "13:12";
    if (std.mem.eql(u8, id, "general")) return "14:22";
    if (std.mem.eql(u8, id, "docs")) return "Yest";
    return null;
}

const sample_rooms = [_]Inbox.Room{
    .{ .id = "design", .title = "Zatrix design", .notification_count = 3, .highlight_count = 1 },
    .{ .id = "dev", .title = "Engineering", .encrypted = true },
    .{ .id = "m", .title = "Morgan", .notification_count = 2 },
    .{ .id = "general", .title = "General" },
    .{ .id = "docs", .title = "Documentation" },
};
const sample_spaces = [_]Inbox.Space{
    .{ .id = "core", .title = "Zatrix Core", .reachable = &.{ "design", "dev", "m", "general", "docs" } },
};
const sample_messages = [_]Inbox.Message{
    .{ .event_id = "$s1", .sender = "@morgan:example.org", .time = "23:52", .timestamp_ms = 1_700_005_920_000, .body = "I put the first set of sketches in the design room." },
    .{ .event_id = "$s2", .sender = "@morgan:example.org", .time = "23:54", .timestamp_ms = 1_700_006_040_000, .body = "Consecutive notes from the same author group tightly while keeping the message body aligned." },
    .{ .event_id = "$s3", .sender = "@alex:example.org", .time = "00:06", .timestamp_ms = 1_700_006_760_000, .body = "The narrow layout looks good.\nCan we keep the room search visible when the window gets smaller?" },
    .{ .event_id = "$s4", .sender = "@morgan:example.org", .time = "00:08", .timestamp_ms = 1_700_006_880_000, .body = "Yes. The room list gets its own view on small screens." },
    .{ .event_id = "$s5", .sender = "@sam:example.org", .time = "00:21", .timestamp_ms = 1_700_007_660_000, .body = "I tried the Paper theme this morning. It works well in daylight and high-contrast rooms." },
    .{ .event_id = "$s6", .sender = "@alex:example.org", .time = "00:32", .timestamp_ms = 1_700_008_320_000, .body = "Let's compare both versions at the next design review." },
};

test {
    _ = ImageCache;
}

test "timeline keeps anchored message steady when an above-viewport message expands" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [24]Inbox.Message = undefined,
        expanded: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            if (self.expanded) {
                self.messages[2].body = "Expanded multiline media preview placeholder.\nLine 2 with extra details about the attachment.\nLine 3 describing dimensions and layout metrics.\nLine 4 confirming anchor preservation.\nLine 5 keeping the reading position steady.\nLine 6 preventing any viewport jump.\nLine 7 testing variable height growth.\nLine 8 ending the expanded block.";
            } else {
                self.messages[2].body = "Short placeholder";
            }
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, std.testing.io, .{ .id = "!var:test", .title = "Var" }, &self.messages, false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [24][16]u8 = undefined;
    for (0..24) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$v_{d:0>2}", .{i});
        scene.messages[i] = .{
            .sender = if (i % 2 == 0) "@alice:test" else "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 120_000,
            .body = if (i == 2) "Short placeholder" else if (i == 12) "Anchor message body" else "Row content for scrolling",
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!var:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;

    const anchor_at_end = tester.findText("Anchor message body") orelse return error.TextNotFound;
    const cur_scroll = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    const desired_scroll = @max(0, cur_scroll + (anchor_at_end.y - (box_rect.y + 80)));
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, desired_scroll);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    const above_before = tester.findText("Short placeholder") orelse return error.TextNotFound;
    try std.testing.expect(above_before.y + above_before.h < box_rect.y);
    const anchor_before = tester.findText("Anchor message body") orelse return error.TextNotFound;

    scene.expanded = true;
    tester.settle(0.2);

    const anchor_after = tester.findText("Anchor message body") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after.y - anchor_before.y) <= 2.0);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
}

test "timeline keeps wheel scroll position across retained frame and next full build" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [30]Inbox.Message = undefined,
        tick: usize = 0,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            ui.text(c, c.print("tick:{d}", .{self.tick}), .{ .size = 12 });
            self.ws.viewTimeline(c, std.testing.io, .{ .id = "!wheel:test", .title = "Wheel" }, &self.messages, false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [30][16]u8 = undefined;
    for (0..30) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$w_{d:0>2}", .{i});
        scene.messages[i] = .{
            .sender = if (i % 2 == 0) "@alice:test" else "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 120_000,
            .body = "Scrollable timeline row body",
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!wheel:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    const cx = box_rect.x + box_rect.w * 0.5;
    const cy = box_rect.y + box_rect.h * 0.5;

    tester.scroll(cx, cy, 120);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(rs.anchor_body_id != 0);

    const before_wheel = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    tester.scroll(cx, cy, 60);
    const after_wheel = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    try std.testing.expect(after_wheel < before_wheel - 10);

    scene.tick += 1;
    tester.ctx.changed = true;
    tester.settle(0.2);
    const after_rebuild = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    try std.testing.expect(@abs(after_rebuild - after_wheel) <= 1.0);
}

test "timeline keeps anchored message body steady when same-author prepend merges it into a group" {
    const Scene = struct {
        ws: Workspace = .{},
        all: [30]Inbox.Message = undefined,
        start: usize = 10,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, std.testing.io, .{ .id = "!grp-pre:test", .title = "Grp" }, self.all[self.start..], false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [30][16]u8 = undefined;
    var body_bufs: [30][32]u8 = undefined;
    for (0..30) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$gp_{d:0>2}", .{i});
        const body = try std.fmt.bufPrint(&body_bufs[i], "Same author msg {d}", .{i});
        scene.all[i] = .{
            .sender = "@alice:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 60_000,
            .body = body,
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 240 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!grp-pre:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, 0);
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    const body_before = tester.findText("Same author msg 10") orelse return error.TextNotFound;
    scene.start = 0;
    tester.ctx.changed = true;
    tester.settle(0.2);
    const body_after = tester.findText("Same author msg 10") orelse return error.TextNotFound;
    try std.testing.expect(@abs(body_after.y - body_before.y) <= 2.0);
}

test "timeline widening clamp preserves anchor and unread boundary instead of jumping to end" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [30]Inbox.Message = undefined,
        count: usize = 26,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, std.testing.io, .{ .id = "!clamp:test", .title = "Clamp" }, self.messages[0..self.count], false, "@alice:test");
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [30][16]u8 = undefined;
    var body_bufs: [30][32]u8 = undefined;
    for (0..30) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$cl_{d:0>2}", .{i});
        const body = if (i < 12)
            "Long wrapped paragraph above the viewport that occupies many lines in a narrow window and collapses dramatically when the window widens."
        else if (i == 16)
            "Clamp anchor target"
        else
            try std.fmt.bufPrint(&body_bufs[i], "Tail row {d}", .{i});
        scene.messages[i] = .{
            .sender = "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 600_000,
            .position = @intCast(i + 1),
            .body = body,
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 320, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!clamp:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    const target_at_end = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    const cur_scroll = ui.scrollOffset(&tester.ctx, scroll_id, .y);
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, @max(0, cur_scroll + (target_at_end.y - (box_rect.y + 40))));
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    scene.count = 28;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("New messages"));
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));
    const anchor_before = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    const scroll_before_widen = ui.scrollOffset(&tester.ctx, scroll_id, .y);

    tester.resize(980, 360);
    tester.settle(0.2);
    try std.testing.expect(ui.scrollMax(&tester.ctx, scroll_id) < scroll_before_widen);
    try std.testing.expect(!rs.following);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(tester.hasText("New messages"));
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));
    const anchor_after = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after.y - anchor_before.y) <= 2.0);
}

test "timeline detects incoming synced messages after scrolling up on an outbox-only timeline" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [22]Inbox.Message = undefined,
        count: usize = 20,

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, std.testing.io, .{ .id = "!outbox-only:test", .title = "OutboxOnly" }, self.messages[0..self.count], false, "@alice:test");
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var txn_bufs: [20][16]u8 = undefined;
    var body_bufs: [20][24]u8 = undefined;
    for (0..20) |i| {
        const txn = try std.fmt.bufPrint(&txn_bufs[i], "txn_{d:0>2}", .{i});
        const body = try std.fmt.bufPrint(&body_bufs[i], "Local echo {d}", .{i});
        scene.messages[i] = .{
            .sender = "@alice:test",
            .time = "",
            .delivery = .queued_offline,
            .transaction_id = txn,
            .body = body,
        };
    }
    scene.messages[20] = .{
        .sender = "@bob:test",
        .time = "10:05",
        .timestamp_ms = 1_700_000_300_000,
        .position = 1,
        .delivery = .synced,
        .event_id = "$first_remote",
        .body = "First remote arrival",
    };

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 240 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!outbox-only:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, 0);
    tester.settle(0.2);
    try std.testing.expect(!rs.following);

    scene.count = 21;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("New messages"));
    try std.testing.expect(tester.hasText("Jump to latest (1 new)"));
}

test "anchor compensation preserves concurrent user wheel input during above-viewport height change" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [24]Inbox.Message = undefined,
        expanded: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            self.messages[2].body = if (self.expanded)
                "Expanded multiline block.\nLine 2.\nLine 3.\nLine 4.\nLine 5.\nLine 6.\nLine 7.\nLine 8."
            else
                "Short";
            const root = ui.div(c).column().sizeFull().bg(c.theme.background);
            defer root.end();
            self.ws.viewTimeline(c, std.testing.io, .{ .id = "!wheel-grow:test", .title = "WheelGrow" }, &self.messages, false, null);
        }
    };

    var scene: Scene = .{};
    defer scene.ws.deinit(std.testing.io);
    var id_bufs: [24][16]u8 = undefined;
    for (0..24) |i| {
        const eid = try std.fmt.bufPrint(&id_bufs[i], "$wg_{d:0>2}", .{i});
        scene.messages[i] = .{
            .sender = if (i % 2 == 0) "@alice:test" else "@bob:test",
            .time = "10:00",
            .timestamp_ms = 1_700_000_000_000 + @as(u64, i) * 120_000,
            .body = if (i == 2) "Short" else if (i == 12) "Wheel grow anchor" else "Row content",
            .event_id = eid,
        };
    }

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 640, .height = 360 });
    defer tester.deinit();
    tester.settle(0.2);

    const rs = scene.ws.room_states.getPtr("!wheel-grow:test") orelse return error.MissingRoomState;
    const scroll_id = rs.scroll_id;
    const box_rect = tester.ctx.rects.get(scroll_id) orelse return error.MissingScrollRect;
    const anchor_init = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;
    ui.setScrollOffset(&tester.ctx, scroll_id, .y, @max(0, ui.scrollOffset(&tester.ctx, scroll_id, .y) + (anchor_init.y - (box_rect.y + 80))));
    tester.settle(0.2);
    const anchor_before = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;

    scene.expanded = true;
    tester.ctx.changed = true;
    tester.scroll(box_rect.x + box_rect.w * 0.5, box_rect.y + box_rect.h * 0.5, 40);
    tester.settle(0.2);

    const anchor_after = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;
    try std.testing.expect(@abs((anchor_after.y - anchor_before.y) - 40.0) <= 3.0);

    const anchor_mid = anchor_after;
    scene.expanded = false;
    tester.ctx.changed = true;
    tester.frame();
    tester.scroll(box_rect.x + box_rect.w * 0.5, box_rect.y + box_rect.h * 0.5, 40);
    tester.settle(0.2);
    const anchor_final = tester.findText("Wheel grow anchor") orelse return error.TextNotFound;
    try std.testing.expect(@abs((anchor_final.y - anchor_mid.y) - 40.0) <= 3.0);
}
