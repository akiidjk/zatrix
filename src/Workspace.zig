const std = @import("std");
const i18n = @import("i18n.zig");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const matrix = @import("matrix");
const design = @import("design.zig");
const Inbox = @import("Inbox.zig");
const Echoes = @import("ui/Echoes.zig");
const SecretStore = @import("SecretStore.zig");
const session_mod = @import("session.zig");
const SpaceOverview = @import("ui/SpaceOverview.zig");
const Create = @import("ui/Create.zig");
const CreateMenu = @import("ui/CreateMenu.zig");
const AccountMenu = @import("ui/AccountMenu.zig");
const Search = @import("ui/Search.zig");
const TimelineFind = @import("ui/TimelineFind.zig");
const ExportChat = @import("ui/ExportChat.zig");
const SlashCommands = @import("ui/SlashCommands.zig");
const Spellcheck = @import("ui/Spellcheck.zig");
const Invites = @import("ui/Invites.zig");
const ThreadView = @import("ui/ThreadView.zig");
const ReplyLine = @import("ui/ReplyLine.zig");
const Media = @import("client/Media.zig");
const MediaFiles = @import("ui/MediaFiles.zig");
const ImageCache = @import("ui/ImageCache.zig");
const PictureViewer = @import("ui/PictureViewer.zig");
const Playback = @import("ui/Playback.zig");
const player_view = @import("ui/MediaPlayer.zig");
const VoiceRecording = @import("ui/VoiceRecording.zig");
const CallController = @import("calls/Controller.zig");
const MediaEngine = @import("calls/MediaEngine.zig");
const RtcLobby = @import("ui/RtcLobby.zig");
const CallView = @import("ui/CallView.zig");
const CallBanner = @import("ui/CallBanner.zig");
const CallOverlay = @import("ui/CallOverlay.zig");
const CallCard = @import("ui/CallCard.zig");
const Rtc = @import("calls/RtcIntegration.zig");
const Avatars = @import("ui/Avatars.zig");
const ContextMenu = @import("ui/ContextMenu.zig");
const Dropdown = @import("ui/Dropdown.zig");
const Invite = @import("ui/Invite.zig");
const PeopleSearch = @import("ui/PeopleSearch.zig");
const ProfileCard = @import("ui/ProfileCard.zig");
const LinkPreviews = @import("ui/LinkPreviews.zig");
const MathCache = @import("ui/MathCache.zig");
const NewMessage = @import("ui/NewMessage.zig");
const DeepLink = @import("client/DeepLink.zig");
const RoomMenu = @import("ui/RoomMenu.zig");
const LongList = @import("ui/LongList.zig");
const Sections = @import("ui/Sections.zig");
const Section = Sections.Section;
const Profile = @import("ui/Profile.zig");
const PackEditor = @import("ui/PackEditor.zig");
const OnboardingEmpty = @import("ui/OnboardingEmpty.zig");
const Home = @import("ui/Home.zig");
const Settings = @import("ui/Settings.zig");
const Sidebars = @import("ui/Sidebars.zig");
const shortcuts = @import("shortcuts.zig");
const EncryptionSetup = @import("ui/EncryptionSetup.zig");
const Devices = @import("ui/Devices.zig");
const OwnDevices = @import("ui/OwnDevices.zig");
const RemoveDevices = @import("ui/RemoveDevices.zig");
const AccountSecurity = @import("ui/AccountSecurity.zig");
const Contacts = @import("ui/Contacts.zig");
const Presence = @import("ui/Presence.zig");
const SignOut = @import("ui/SignOut.zig");
const Verification = @import("ui/Verification.zig");
const LinkDevice = @import("ui/LinkDevice.zig");
const Notifications = @import("ui/Notifications.zig");
const NotificationsPage = @import("ui/NotificationsPage.zig");
const Mentions = @import("ui/Mentions.zig");
const MessageActions = @import("ui/MessageActions.zig");
const Tray = @import("ui/Tray.zig");
const MessageText = @import("ui/MessageText.zig");
const Markdown = @import("client/Markdown.zig");
const Locations = @import("ui/Locations.zig");
const Polls = @import("ui/Polls.zig");
const Report = @import("ui/Report.zig");
const SeenBy = @import("ui/SeenBy.zig");
const SourceDialog = @import("ui/SourceDialog.zig");
const TimelineRows = @import("ui/TimelineRows.zig");
const Moderation = @import("ui/Moderation.zig");
const Workspace = @This();
const Text = []const u8;
const gpa = std.heap.c_allocator;

pub const Transfer = struct {
    id: u64,
    kind: Kind,
    label: []u8,
    cache_key: ?[]u8 = null,
    /// Where it was started, for its notice.
    place: Notice.Place,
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

/// What became of an action, in words. It shows only where it belongs.
const Notice = struct {
    text: []u8,
    kind: Kind,
    place: Place,
    /// It was drawn, so leaving its place forgets it.
    seen: bool = false,
    /// When it goes by itself, once that is known.
    until: ?f64 = null,
    /// The transfers above the composer or the sent message say it too.
    is_transfer: bool = false,

    /// Only what is `done` goes by itself.
    const Kind = enum { progress, done, failed };

    const Place = union(enum) {
        /// The hash of its ID.
        room: u64,
        spaces,
        settings,
        search,

        pub fn ofRoom(id: Text) Place {
            return .{ .room = std.hash.Wyhash.hash(0, id) };
        }
    };

    const seconds = 5;

    fn isUnread(self: Notice) bool {
        return self.kind == .failed and !self.seen;
    }
};

pub const InspectedDevices = struct {
    user_id: []u8,
    devices: []DeviceEntry,

    pub const DeviceEntry = struct {
        device_id: []u8,
        display_name: ?[]u8 = null,
        /// Public fingerprint key, unpadded base64.
        ed25519: ?[]u8 = null,
        /// Signed by an identity of its owner that this device verified. Nothing else makes a device verified.
        cross_signing_trusted: bool = false,
        /// Signed by its owner, whether or not this device can check the identity of the owner.
        cross_signed_by_owner: bool = false,
        /// Only on this device.
        blocked: bool = false,
        /// Blocking or unblocking did not work.
        failed: bool = false,
        /// The server listed it, which says nothing about its keys.
        from_server: bool = false,
        /// The crypto store was read, so a missing key means that the device has none.
        crypto_checked: bool = false,
        /// Milliseconds since the Unix epoch, as the server says. Can be some minutes out of date.
        last_seen_ts: ?i64 = null,
        last_seen_ip: ?[]u8 = null,

        pub const Trust = enum {
            verified,
            not_verified,
            blocked,
            /// It is signed in without encryption keys.
            no_encryption,
            /// Nobody could check its keys.
            unknown,

            pub fn label(self: Trust) Text {
                return switch (self) {
                    .verified => i18n.mark("Verified"),
                    .not_verified => i18n.mark("Not verified"),
                    .blocked => i18n.mark("Blocked"),
                    .no_encryption => i18n.mark("No encryption"),
                    .unknown => i18n.mark("Unknown"),
                };
            }
        };

        fn init(device: Inbox.Crypto.Device) !DeviceEntry {
            const device_id = try gpa.dupe(u8, device.device_id);
            errdefer gpa.free(device_id);
            const display_name = if (device.display_name) |text| try gpa.dupe(u8, text) else null;
            errdefer if (display_name) |text| gpa.free(text);
            return .{
                .device_id = device_id,
                .display_name = display_name,
                .ed25519 = if (device.ed25519) |key| try gpa.dupe(u8, key) else null,
                .cross_signing_trusted = device.is_cross_signing_trusted,
                .cross_signed_by_owner = device.is_cross_signed_by_owner,
                .blocked = device.local_trust == .blacklisted,
            };
        }

        fn deinit(self: DeviceEntry) void {
            gpa.free(self.device_id);
            if (self.display_name) |text| gpa.free(text);
            if (self.ed25519) |key| gpa.free(key);
            if (self.last_seen_ip) |ip| gpa.free(ip);
        }

        fn setListed(self: *DeviceEntry, found: matrix.devices.Device) !void {
            const display_name = if (found.display_name) |text| try gpa.dupe(u8, text) else null;
            if (self.display_name) |old| gpa.free(old);
            self.display_name = display_name;
            if (found.last_seen_ip) |ip| self.last_seen_ip = try gpa.dupe(u8, ip);
            self.last_seen_ts = found.last_seen_ts;
            self.from_server = true;
        }

        pub fn isTrusted(self: DeviceEntry) bool {
            return self.cross_signing_trusted;
        }

        pub fn trust(self: DeviceEntry) Trust {
            if (self.blocked) return .blocked;
            if (self.isTrusted()) return .verified;
            if (self.ed25519 != null) return .not_verified;
            return if (self.from_server and self.crypto_checked) .no_encryption else .unknown;
        }

        pub fn name(self: DeviceEntry) Text {
            const text = self.display_name orelse return self.device_id;
            return if (text.len > 0) text else self.device_id;
        }

        fn isBefore(_: void, a: DeviceEntry, b: DeviceEntry) bool {
            return std.mem.lessThan(u8, a.device_id, b.device_id);
        }

        /// The last used first, and those without a time after all others.
        fn wasUsedLater(_: void, a: DeviceEntry, b: DeviceEntry) bool {
            if (a.last_seen_ts != b.last_seen_ts) return (a.last_seen_ts orelse -1) > (b.last_seen_ts orelse -1);
            return switch (std.mem.order(u8, a.name(), b.name())) {
                .lt => true,
                .gt => false,
                .eq => isBefore({}, a, b),
            };
        }
    };

    pub fn init(user_id: Text, found: []const Inbox.Crypto.Device) !InspectedDevices {
        const owner = try gpa.dupe(u8, user_id);
        errdefer gpa.free(owner);
        var devices: std.ArrayList(DeviceEntry) = .empty;
        errdefer {
            for (devices.items) |device| device.deinit();
            devices.deinit(gpa);
        }
        try devices.ensureTotalCapacity(gpa, found.len);
        for (found) |device| if (!device.is_deleted) devices.appendAssumeCapacity(try .init(device));
        // The store has no order, and rows must not move with every sync.
        std.mem.sort(DeviceEntry, devices.items, {}, DeviceEntry.isBefore);
        return .{ .user_id = owner, .devices = try devices.toOwnedSlice(gpa) };
    }

    /// The server decides which devices there are, and `keys` only adds what the crypto store knows about
    /// them. Null while it cannot be read.
    pub fn merge(user_id: Text, server: []const matrix.devices.Device, keys: ?[]const Inbox.Crypto.Device) !InspectedDevices {
        const owner = try gpa.dupe(u8, user_id);
        errdefer gpa.free(owner);
        var devices: std.ArrayList(DeviceEntry) = .empty;
        errdefer {
            for (devices.items) |device| device.deinit();
            devices.deinit(gpa);
        }
        try devices.ensureTotalCapacity(gpa, server.len);
        for (server) |device| {
            const known = for (keys orelse &.{}) |known| {
                if (!known.is_deleted and std.mem.eql(u8, known.device_id, device.device_id)) break known;
            } else null;
            devices.appendAssumeCapacity(if (known) |key| try .init(key) else .{ .device_id = try gpa.dupe(u8, device.device_id) });
            const entry = &devices.items[devices.items.len - 1];
            entry.crypto_checked = keys != null;
            try entry.setListed(device);
        }
        std.mem.sort(DeviceEntry, devices.items, {}, DeviceEntry.wasUsedLater);
        return .{ .user_id = owner, .devices = try devices.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *InspectedDevices) void {
        gpa.free(self.user_id);
        for (self.devices) |device| device.deinit();
        gpa.free(self.devices);
        self.* = undefined;
    }
};

pub const MainView = enum {
    timeline,
    home,
    notifications,
    space_overview,
    media_files,
    search,
    invite,
};

pub const RoomFilter = enum {
    all,
    unread,
    direct,
    rooms,
    mentions,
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
    /// Only here, as the server did not answer.
    local_sign_out,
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
    list: ui.VirtualList = .{},
    rows: TimelineRows = .{},
    loaded_limit: usize = Inbox.Reader.default_page_size,
    /// The end was in view when the timeline was last built.
    following: bool = true,
    has_seen_messages: bool = false,
    last_seen_pos: ?i64 = null,
    unread_below_count: usize = 0,
    /// Scrolling near the top loads more.
    more_history: bool = false,
    /// How many messages the last load found, and how many loads in a row added none.
    loaded_messages: usize = 0,
    empty_loads: u8 = 0,

    fn deinit(self: *RoomState, c: ?*ui.Context) void {
        self.list.reset(c);
        self.rows.deinit();
    }

    /// The oldest message that has to stay loaded: the one being read, or the first unread one.
    pub fn pinnedMinPos(self: *const RoomState) ?i64 {
        if (self.list.following()) return null;
        const unread: ?i64 = self.last_seen_pos orelse if (self.has_seen_messages) 0 else null;
        const rows = self.rows.rows.items;
        const reading = for (rows[@min(self.list.top() orelse rows.len, rows.len)..]) |row| {
            if (row.position) |at| break at;
        } else return unread;
        return @min(reading, unread orelse reading);
    }
};

query: ui.TextBuffer = .{},
overlay_query: ui.TextBuffer = .{},
/// The room that the arrows chose in the quick switcher, by the hash of its ID, and the text it belongs to.
overlay_room: ?u64 = null,
overlay_hash: u64 = 0,
/// The one whose row had the keyboard last.
overlay_focus: u64 = 0,
command_query: ui.TextBuffer = .{},
/// The command that Enter runs, among the ones that show.
command_index: usize = 0,
command_hash: u64 = 0,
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
/// Deferred action when interacting with a participant in a voice room that is not selected yet.
pending_person: ?struct {
    room: []u8,
    user: []u8,
    action: PersonAction = .profile,
} = null,
/// Where the currently dragged sidebar room row came from, so Space moves unlink only that source.
drag_origin: ?DragOrigin = null,
/// Unlink requests waiting for their destination Space link request (keyed by action ID) to succeed.
pending_unlinks: std.AutoHashMapUnmanaged(u64, PendingUnlink) = .empty,
pending_call_view: bool = false,
show_room: bool = false,
send_error: bool = false,
session_generation: u64 = 1,

main_view: MainView = .timeline,
room_filter: RoomFilter = .all,
/// The Space that filters the room list. Null is Home.
space_id: ?[]u8 = null,
/// Parent Spaces navigated through to reach `space_id` (most recent last).
space_trail: std.ArrayList([]u8) = .empty,
/// The room that was last open in each Space.
last_space_room: std.StringHashMapUnmanaged([]u8) = .empty,
side_panel_open: bool = false,
/// The same panel as a page over the conversation, in a window too narrow for both.
side_page: bool = false,
sidebars: Sidebars = .{},
/// A combination of keys pressed one of the buttons at the composer, which are drawn later in the frame.
pressed: ?shortcuts.Action = null,
/// How wide the messages can be, as of the last frame.
column_w: f32 = std.math.floatMax(f32),
side_panel_tab: SideTab = .details,
/// The last frame drew the members in the side panel.
are_members_drawn: bool = false,
quick_switcher_open: bool = false,
command_palette_open: bool = false,
attachment_notice: bool = false,
spaces: SpaceOverview = .{},
search: Search = .{},
find: TimelineFind = .{},
/// That of the system, as this also words notices before the first `view`.
system_locale: i18n.Locale = .en,
/// The theme that `view` draws with.
system: ?design.System = null,
export_chat: ExportChat = .{},
slash: SlashCommands = .{},
spelling: Spellcheck = .{},
/// Requests of slash commands, which nothing else tells the end of.
commands: std.AutoHashMapUnmanaged(u64, void) = .empty,
invites: Invites = .{},
threads: ThreadView = .{},
message_actions: MessageActions = .{},
polls: Polls = .{},
locations: Locations = .{},
report: Report = .{},
source: SourceDialog = .{},
echoes: Echoes = .{},
/// Rooms that were open before, so that they show at once again. The newest is last.
pages: std.ArrayList(RoomPage) = .empty,
/// The users that `pages` leave out, as a hash.
ignored: u64 = std.hash.Wyhash.hash(0, ""),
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
/// The caption of an attachment that was sent while it still loaded, of `zeroing_gpa`. It left the
/// composer, whose text belongs to no attachment as long as this is set. If the attachment does not go
/// out, it returns once the composer is empty.
held_caption: ?[]u8 = null,
staged_notice: ?[]u8 = null,
/// A link to follow once there is a session with rooms. Never on disk, and gone with the session.
link: DeepLink.Pending = .{},
/// What the composer and the header of a room have no space for.
more_menu: Dropdown = .{},
profile_card: ProfileCard = .{},
/// What the dock below the room list says in this frame. Null while it is not there.
dock_status: ?Text = null,
/// The dialog. `invite_input` is in the side panel.
invite: Invite = .{},
voices: VoiceRecording = .{},
/// Goes on in every room and page, but not after the session.
calls: CallController = .{},
call_view: CallView = .{},
call_overlay: CallOverlay = .{},
/// The call of a room. From the first frame of a session to its end.
rtc: ?Rtc.Host = null,
/// The rooms that it knows, as `Worker.room_changes`.
rtc_rooms: u64 = 0,
/// The messages of a call room are shown instead of its call.
show_messages: bool = true,
rtc_connected_at: ?u64 = null,
/// The call of any other room is shown instead of its messages.
show_call: bool = false,
/// The call that the system was told about.
rung: u64 = 0,
/// The composer and what is over it, as of the last frame with one. The small picture stays between.
chat_id: u64 = 0,
composer_id: u64 = 0,
image_cache: ImageCache = .{},
picture_viewer: PictureViewer = .{},
playback: Playback = .{},
avatars: Avatars = .{},
math: MathCache = .{},
link_previews: LinkPreviews = .{},
new_message: NewMessage = .{},
create: Create = .{},
room_menu: RoomMenu = .{},
/// The dialog for a new section of the room list.
sections: Sections = .{},
/// During a drag, how far the list was moved to make up for the sections that are only there then.
drag_shift: ?f32 = null,
/// The room whose row had the keyboard last, by `Dragged.payloadOf`. Dialogs give it back.
list_focus: u64 = 0,
create_menu: CreateMenu = .{},
/// What can be done with the room list, or with one of the user's own sections. Their tag owns it then.
list_menu: Dropdown = .{},
/// The invite that has the page.
invite_open: ?[]u8 = null,
/// Hashes of the IDs of the rooms that were open, the last one first. 0 is a free place.
recent_rooms: [12]u64 = @splat(0),
accounts: AccountMenu = .{},
/// What had the keyboard before a dialog opened, while one is.
dialog_focus: ?u64 = null,
/// The open room was marked as unread while the user looks at it, so it stays so until they come back.
marked_here: bool = false,
/// Joins the room that replaced another one.
follow_action_id: ?u64 = null,
/// That room, opened once a sync has it.
awaited: ?[]u8 = null,
/// The room or Space whose settings are open in a dialog.
managed_id: ?[]u8 = null,
/// The page they open with.
manage_tab: ?Moderation.FullTab = null,
/// What `moderation` is about, by the hash of its ID.
managed: u64 = 0,
profile: Profile = .{},
pack_editor: PackEditor = .{},
transfers: std.ArrayList(Transfer) = .empty,
/// Pictures that were loaded without being asked for, by the hash of their cache key.
/// True once loaded: if the cache forgets such a picture, it may load again after it left the view.
auto_fetched: std.AutoHashMapUnmanaged(u64, bool) = .empty,
active_thread_root: ?[]u8 = null,

backfill_action_id: ?u64 = null,
/// Older messages could not be fetched. They are asked for again by hand, or if another try can work,
/// after the sync with this number and this time.
history_failed: ?struct { sync: u64, until: std.Io.Timestamp } = null,
invite_action_id: ?u64 = null,
leave_action_id: ?u64 = null,
/// The devices of a member, in the side panel.
devices_action_id: ?u64 = null,
inspected_devices: ?InspectedDevices = null,
/// The box in the side panel that shows them.
inspected_box: u64 = 0,
/// The member whose row in the side panel had the keyboard last, by `Moderation.hashOf`. Dialogs give it back.
member_focus: u64 = 0,
/// Those of the user.
own_devices: OwnDevices = .{},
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
sign_out: SignOut = .{},
remove_devices: RemoveDevices = .{},
account_security: AccountSecurity = .{},
contacts: Contacts = .{},
presence: Presence = .{},
verification: Verification = .{},
link_device: LinkDevice = .{},
action_notice: ?Notice = null,
/// Failures nobody read yet, at most one for each place. `action_notice` has its place not in here.
waiting_failures: std.ArrayList(Notice) = .empty,
/// Where an action was started, by its ID, if its request does not say.
action_places: std.AutoHashMapUnmanaged(u64, Notice.Place) = .empty,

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

/// In place of the root for the draft of a thread that has none yet. An event ID starts with `$`.
const new_thread = "new";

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

pub fn purgeEditId(c: *ui.Context, id: u64) void {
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

fn setNotice(self: *Workspace, place: Notice.Place, kind: Notice.Kind, msg: Text) void {
    self.putNotice(place, kind, msg, false);
}

/// Shows one notice at a time. An unread failure gives way only to another failure of its place,
/// and waits while a notice of another place shows.
fn putNotice(self: *Workspace, place: Notice.Place, kind: Notice.Kind, msg: Text, is_transfer: bool) void {
    self.recallFailure(place);
    if (self.action_notice) |old| if (old.isUnread()) {
        if (!std.meta.eql(old.place, place)) {
            self.waiting_failures.append(gpa, old) catch return;
            self.action_notice = null;
        } else if (kind != .failed or is_transfer) return;
    };
    const text = gpa.dupe(u8, msg) catch return;
    self.clearNotice();
    // The row of a failed transfer keeps saying it, and a retry there would leave this behind.
    self.action_notice = .{ .text = text, .kind = kind, .place = place, .is_transfer = is_transfer, .seen = is_transfer and kind == .failed };
}

/// Makes the failure that waits for `place` the current notice.
fn recallFailure(self: *Workspace, place: Notice.Place) void {
    for (self.waiting_failures.items, 0..) |*waiting, index| {
        if (!std.meta.eql(waiting.place, place)) continue;
        const current = self.action_notice;
        self.action_notice = waiting.*;
        if (current != null and current.?.isUnread()) {
            waiting.* = current.?;
        } else {
            if (current) |old| gpa.free(old.text);
            _ = self.waiting_failures.swapRemove(index);
        }
        return;
    }
}

pub fn clearNotice(self: *Workspace) void {
    if (self.action_notice) |old| gpa.free(old.text);
    self.action_notice = null;
}

/// Forgets what the notice says of a transfer of `place`, once the user dealt with its row.
fn clearTransferNotice(self: *Workspace, place: Notice.Place) void {
    if (self.action_notice) |notice| if (notice.is_transfer and std.meta.eql(notice.place, place)) self.clearNotice();
}

/// The notice to draw at `place`, if it is from there.
fn noticeAt(self: *Workspace, place: Notice.Place) ?Text {
    const notice = if (self.action_notice) |*n| n else return null;
    // Under a dialog nobody reads it.
    if (!std.meta.eql(notice.place, place) or (self.hasDialog() and place != .settings)) return null;
    notice.seen = true;
    return notice.text;
}

fn roomPlace(self: *const Workspace) Notice.Place {
    return .ofRoom(self.selected orelse "");
}

/// Where the user is, or null where no notice belongs.
fn currentPlace(self: *const Workspace, c: *const ui.Context) ?Notice.Place {
    if (self.settings.is_open) return .settings;
    return switch (self.main_view) {
        // A narrow window shows the room list instead of the room.
        .timeline => if (c.size.w < design.space.compact_breakpoint and !self.show_room) null else self.roomPlace(),
        .media_files => self.roomPlace(),
        .space_overview => .spaces,
        .search => .search,
        .home, .notifications, .invite => null,
    };
}

/// Where the outcome of a request belongs, whatever is open by now.
fn placeOf(self: *const Workspace, request: Inbox.Action.Request) Notice.Place {
    return switch (request) {
        .join_room, .knock_room, .create_room, .update_space_children => .spaces,
        inline else => |r| if (@typeInfo(@TypeOf(r)) == .@"struct" and @hasField(@TypeOf(r), "room_id") and @FieldType(@TypeOf(r), "room_id") == Text) .ofRoom(r.room_id) else self.roomPlace(),
    };
}

/// Where to tell what was started here. A screen without notices leaves it to the conversation.
fn herePlace(self: *const Workspace, c: *const ui.Context) Notice.Place {
    return self.currentPlace(c) orelse self.roomPlace();
}

/// Forgets a notice whose time is over, or whose place was left after it was read there.
fn settleNotice(self: *Workspace, c: *ui.Context) void {
    const here = self.currentPlace(c);
    if (here) |place| self.recallFailure(place);
    const notice = if (self.action_notice) |*n| n else return;
    if (notice.seen and !std.meta.eql(@as(?Notice.Place, notice.place), here)) return self.clearNotice();
    if (notice.kind != .done) return;
    const until = notice.until orelse c.time + Notice.seconds;
    notice.until = until;
    if (c.time >= until) return self.clearNotice();
    // Nothing else draws a frame while the window is idle.
    c.frameIn(@floatCast(until - c.time));
}

/// Of the last frame. Work between two frames leaves texts too.
pub fn locale(self: *const Workspace) i18n.Locale {
    return self.settings.language.resolve(self.system_locale);
}

fn t(self: *const Workspace, comptime source: Text) Text {
    return self.locale().t(source);
}

fn fmt(self: *const Workspace, c: *ui.Context, comptime source: Text, args: anytype) Text {
    return self.locale().fmt(c, source, args);
}

fn tr(self: *const Workspace, marked: Text) Text {
    return self.locale().tr(marked);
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
    if (self.staged_attachment) |*att| {
        if (att.voice != null) self.playback.stopOwn(att.id);
        att.deinit(gpa);
    }
    self.staged_attachment = null;
}

fn setHeldCaption(self: *Workspace, caption: ?[]u8) void {
    if (self.held_caption) |old| session_mod.zeroing_gpa.free(old);
    self.held_caption = caption;
}

/// Whether an attachment was sent and waits until it has loaded. Another one must not take its place.
fn isSending(self: *const Workspace) bool {
    return if (self.staged_attachment) |att| att.is_sent else false;
}

/// Puts the text of an attachment that did not go out back into an empty composer. A reply would take
/// it to the wrong place.
fn returnCaption(self: *Workspace, c: *ui.Context, room: Text) void {
    const caption = self.held_caption orelse return;
    if (self.isSending() or self.message_actions.mode != .none) return;
    const draft = self.draftFor(room) orelse return;
    if (draft.text().len > 0) return;
    draft.set(caption);
    self.setHeldCaption(null);
    c.changed = true;
}

/// Leaves the text of an attachment that did not go out in the draft of its room, before a newer text.
fn leaveCaption(self: *Workspace) void {
    const caption = self.held_caption orelse return;
    defer self.setHeldCaption(null);
    const draft = self.draftFor(self.selected orelse return) orelse return;
    if (caption.len == 0) return;
    if (draft.text().len == 0) return draft.set(caption);
    const z = session_mod.zeroing_gpa;
    const both = std.mem.concat(z, u8, &.{ caption, "\n", draft.text() }) catch return;
    defer z.free(both);
    draft.set(both);
}

/// Takes over a voice message that was recorded in this room, now or before the user left it.
fn settleVoice(self: *Workspace, c: *ui.Context, rooms: []const Inbox.Room, room: ?Text) void {
    if (self.voices.poll(c, room)) |text| self.setStagedNotice(self.tr(text));
    while (self.voices.takeSent()) |kept| self.sendVoice(rooms, kept);
    if (self.isSending()) return;
    const voice = self.voices.takeKept(room orelse return) orelse return;
    self.clearStagedAttachment();
    self.staged_attachment = voice;
    self.staged_attachment.?.id = self.staged_count;
    self.staged_count += 1;
    c.changed = true;
}

/// Sends a voice message to its room, whichever is open by now. If that does not work it is kept there.
fn sendVoice(self: *Workspace, rooms: []const Inbox.Room, taken: VoiceRecording.Kept) void {
    var kept = taken;
    const is_here = std.mem.eql(u8, self.selected orelse "", kept.room);
    const refusal: ?Text = for (rooms) |room| {
        if (!std.mem.eql(u8, room.id, kept.room)) continue;
        break self.uploadRefusal(room) orelse if (self.upload(room, kept.attachment, null) == null) self.tr(upload_failed) else {
            VoiceRecording.free(&kept);
            if (is_here) self.setStagedNotice(null);
            return;
        };
    } else null;
    if (refusal) |text| if (is_here) self.setStagedNotice(text) else self.setNotice(.ofRoom(kept.room), .failed, text);
    kept.is_sent = false;
    self.voices.kept.append(gpa, kept) catch VoiceRecording.free(&kept);
}

const not_in_call = i18n.mark("Not possible during a call.");

fn toggleVoice(self: *Workspace, room: Text) void {
    if (self.calls.isBusy() or self.calls.is_elsewhere) return self.setStagedNotice(self.tr(not_in_call));
    if (self.voices.recorder == null) {
        if (self.staged_attachment != null) return self.setStagedNotice(self.attachRefusal() orelse self.t("Send or remove the attachment first."));
        if (self.message_actions.active()) return self.setStagedNotice(self.t("Send or cancel the reply or edit first."));
        // The microphone would hear it.
        self.playback.stop();
        self.setStagedNotice(null);
    }
    if (!self.voices.toggle(room, self.settings.calls.microphone.text())) self.setStagedNotice(self.t("The recording could not start."));
}

/// Why nothing can be attached now. A file can be attached again, but nothing brings back a voice message.
fn attachRefusal(self: *const Workspace) ?Text {
    if (self.isSending()) return self.t("The attachment before this one is still being sent.");
    if (self.voices.isIn(self.selected orelse "")) return self.t("Finish the recording first.");
    const att = self.staged_attachment orelse return null;
    return if (att.voice != null) self.t("Send or remove the voice message first.") else null;
}

/// Stages a local file for sending with the composer, as what its name says it is. Headless-testable
/// seam used by the attach button, drag-and-drop handler, and tests.
pub fn stageAttachment(self: *Workspace, io: std.Io, path: Text) bool {
    return self.stageAs(io, path, .by_type);
}

/// A `document` is a file like any other, also if it is a picture: nothing is shown or read of it.
pub fn stageAs(self: *Workspace, io: std.Io, path: Text, as: enum { by_type, document }) bool {
    if (self.attachRefusal()) |text| {
        self.setStagedNotice(text);
        return false;
    }
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    if (trimmed.len == 0) {
        self.setStagedNotice(self.t("No file was chosen."));
        return false;
    }
    const size = ImageCache.readFileSize(io, trimmed) catch {
        self.setStagedNotice(self.t("The file could not be read."));
        return false;
    };
    const path_copy = gpa.dupe(u8, trimmed) catch return false;
    errdefer gpa.free(path_copy);
    const name_copy = gpa.dupe(u8, std.fs.path.basename(trimmed)) catch return false;
    errdefer gpa.free(name_copy);
    var inferred = ImageCache.inferAttachment(trimmed);
    if (as == .document) inferred.msgtype = .file;
    self.clearStagedAttachment();
    self.staged_attachment = .{
        .path = path_copy,
        .filename = name_copy,
        .size = size,
        .msgtype = inferred.msgtype,
        .content_type = inferred.content_type,
        .id = self.staged_count,
    };
    if (inferred.msgtype == .image or inferred.msgtype == .video) self.staged_attachment.?.loadPicture(io);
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
    const refusal: ?Text = if (self.attachRefusal()) |text|
        text
    else if (png.len < 24 or !std.mem.eql(u8, ImageCache.contentType(png) orelse "", "image/png"))
        self.t("The pasted picture could not be read.")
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
    const failed = self.t("Could not paste.");
    // NanoUI refuses a larger one before it converts it, and returns null as for an empty clipboard.
    c.clipboard.image_limit = Media.max_fetch_bytes;
    if (c.pasteFiles(gpa) catch return self.setStagedNotice(failed)) |paths| {
        defer nanoui.dialog.freePaths(gpa, paths);
        if (self.stageAttachment(io, paths[0]) and paths.len > 1) self.setStagedNotice(self.t("Only one file can be attached at a time. This is the first."));
    } else if (c.pasteImage(session_mod.zeroing_gpa) catch return self.setStagedNotice(failed)) |png| {
        self.stagePicture(png);
    } else if (c.input.paste_no_text) self.setStagedNotice(self.fmt(c, "Nothing to paste, or the picture is over {d} MiB.", .{Media.max_fetch_bytes >> 20}));
}

fn trackTransfer(self: *Workspace, id: u64, kind: Transfer.Kind, label: Text, cache_key: ?Text, place: Notice.Place) void {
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
        .place = place,
    }) catch {
        gpa.free(label_copy);
        if (key_copy) |k| gpa.free(k);
    };
}

fn findTransferIndex(self: *const Workspace, id: u64) ?usize {
    for (self.transfers.items, 0..) |transfer, i| {
        if (transfer.id == id) return i;
    }
    return null;
}

fn hasActiveTransferForKey(self: *const Workspace, cache_key: Text) ?u64 {
    for (self.transfers.items) |transfer| {
        if (transfer.state != .active) continue;
        if (transfer.cache_key) |k| {
            if (std.mem.eql(u8, k, cache_key)) return transfer.id;
        }
    }
    return null;
}

/// Starts fetching media bytes into the bounded in-memory image cache and tracks progress.
pub fn requestFetchMedia(self: *Workspace, source: matrix.media_events.Source, content_type: ?Text, label: Text) ?u64 {
    var key_buf: [256]u8 = undefined;
    return self.fetchAloud(source, content_type, label, if (ImageCache.sourceKey(&key_buf, source)) |key| .{ .key = key } else null);
}

/// Fetches what the timeline would show of a picture.
fn requestPreview(self: *Workspace, c: *ui.Context, sys: design.System, content: matrix.media_events.MediaContent) void {
    var key_buf: [512]u8 = undefined;
    const preview = if (ImageCache.isSupportedImageContent(content)) self.image_cache.preview(&key_buf, content, sys.chat.pictureBox(), c.scale) else null;
    const content_type = if (content.info) |info| info.mimetype else null;
    const label = content.filename orelse content.body;
    _ = if (preview == null) self.requestFetchMedia(content.source, content_type, label) else self.fetchAloud(content.source, content_type, label, preview);
}

fn fetchAloud(self: *Workspace, source: matrix.media_events.Source, content_type: ?Text, label: Text, preview: ?ImageCache.Preview) ?u64 {
    const cache_key = if (preview) |p| p.key else null;
    if (cache_key) |k| {
        if (self.hasActiveTransferForKey(k)) |existing| return existing;
    }
    const id = self.worker.submit(.{ .fetch_media = .{
        .source = source,
        .content_type = content_type,
        .smaller = if (preview) |p| p.smaller else null,
    } }) orelse {
        self.setNotice(self.roomPlace(), .failed, self.t("Could not start the download."));
        return null;
    };
    self.trackTransfer(id, .download, label, cache_key, self.roomPlace());
    self.putNotice(self.roomPlace(), .progress, self.t("Downloading…"), true);
    return id;
}

/// Loads a picture that came into view, once. One that fails waits for the button. Until the
/// server answers, only the disk is asked, which does not count as that.
fn autoFetch(self: *Workspace, source: matrix.media_events.Source, content_type: ?Text, size: ?u64, preview: ImageCache.Preview, label: Text, limit: u64) void {
    const cache_key = preview.key;
    const local = self.worker.offline or !self.worker.ready;
    if (local and !self.worker.loaded) return;
    if (preview.smaller == null and (size orelse 0) > limit) return;
    const seen = self.auto_fetched.getOrPut(gpa, std.hash.Wyhash.hash(@intFromBool(local), cache_key)) catch return;
    if (seen.found_existing) return;
    seen.value_ptr.* = false;
    if (!self.fetchQuietly(source, content_type, preview, label, limit, local)) _ = self.auto_fetched.remove(seen.key_ptr.*);
}

/// Says nothing about the download, also if it fails.
fn fetchQuietly(self: *Workspace, source: matrix.media_events.Source, content_type: ?Text, preview: ImageCache.Preview, label: Text, limit: u64, local: bool) bool {
    const id = self.worker.submit(.{ .fetch_media = .{
        .source = source,
        .content_type = content_type,
        .max_bytes = limit,
        .smaller = preview.smaller,
        .local = local,
    } }) orelse return false;
    self.submitSilentAction(id);
    self.trackTransfer(id, .thumbnail, label, preview.key, self.roomPlace());
    if (self.findTransferIndex(id)) |index| self.transfers.items[index].quiet = true;
    return true;
}

/// Opens the picture that is in the cache by `preview_key`, and gets the whole one.
fn openPicture(self: *Workspace, c: *ui.Context, content: matrix.media_events.MediaContent, preview_key: Text) void {
    self.picture_viewer.open(c, content, preview_key, self.selected);
    // The viewer could not show it.
    if (content.info) |info| if ((info.size orelse 0) > ImageCache.max_entry_bytes)
        if (self.picture_viewer.shown) |shown| self.image_cache.putBroken(shown.key);
    self.loadShown();
}

fn loadShown(self: *Workspace) void {
    const shown = self.picture_viewer.shown orelse return;
    if (self.image_cache.contains(shown.key) or self.hasActiveTransferForKey(shown.key) != null) return;
    _ = self.fetchQuietly(shown.source, null, .{ .key = shown.key }, shown.label, ImageCache.max_entry_bytes, false);
}

/// Starts saving media to `path` via `Action.Request.save_media`. Headless-testable seam.
pub fn requestSaveMedia(self: *Workspace, source: matrix.media_events.Source, path: Text, label: Text, overwrite: bool) ?u64 {
    const id = self.worker.submit(.{ .save_media = .{
        .source = source,
        .path = path,
        .overwrite = overwrite,
    } }) orelse {
        self.setNotice(self.roomPlace(), .failed, self.t("Could not save the file."));
        return null;
    };
    self.trackTransfer(id, .save, label, null, self.roomPlace());
    self.putNotice(self.roomPlace(), .progress, self.t("Saving…"), true);
    return id;
}

fn openSaveDialogAndSave(self: *Workspace, source: matrix.media_events.Source, filename: Text) void {
    const picked = nanoui.dialog.save(gpa, .{
        .title = self.t("Save file"),
        .name = filename,
    }) catch {
        self.setNotice(self.roomPlace(), .failed, self.t("The dialog to save files is not available on this system."));
        return;
    };
    const path = picked orelse return;
    defer gpa.free(path);
    _ = self.requestSaveMedia(source, path, filename, true);
}

fn openAttachDialog(self: *Workspace, io: std.Io, is_document: bool) void {
    const picked = nanoui.dialog.open(gpa, .{
        .title = if (is_document) self.t("Attach a document") else self.t("Attach a photo or video"),
        .files = true,
        .multiple = false,
        .filters = if (is_document) &.{} else &.{.{ .name = self.t("Photos and videos"), .extensions = ImageCache.picture_extensions }},
    }) catch {
        self.setStagedNotice(self.t("The dialog to open files is not available on this system."));
        return;
    };
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    if (paths.len > 0) _ = self.stageAs(io, paths[0], if (is_document) .document else .by_type);
}

/// Sends the currently staged attachment for `room`, using `caption` if non-empty.
/// Refuses cleanly without crashing when an encrypted room lacks ready crypto. A picture that still
/// loads has no size yet, so `settleAttachment` sends it later, with a copy of `caption`.
pub fn sendStagedAttachment(self: *Workspace, room: Inbox.Room, caption: ?Text) ?u64 {
    const att = self.staged_attachment orelse return null;
    if (self.uploadRefusal(room)) |text| {
        self.setStagedNotice(text);
        return null;
    }
    if (att.loading != null) {
        self.setHeldCaption(session_mod.zeroing_gpa.dupe(u8, caption orelse "") catch return null);
        self.staged_attachment.?.is_sent = true;
        return null;
    }
    const id = self.upload(room, att, caption) orelse {
        self.setStagedNotice(self.tr(upload_failed));
        return null;
    };
    self.clearStagedAttachment();
    self.setStagedNotice(null);
    return id;
}

const upload_failed = i18n.mark("Could not start the upload.");

/// Why no file can go to the room now.
fn uploadRefusal(self: *Workspace, room: Inbox.Room) ?Text {
    if (room.tombstone != null) return self.t("This room has been replaced, so the file was not sent.");
    if (!room.encrypted) return null;
    if (!Inbox.Crypto.enabled) return self.t("This build has no encryption, so the file was not sent.");
    return switch (self.worker.crypto.getStatus()) {
        .ready => null,
        .locked => self.t("The system keyring is locked, so the file was not sent."),
        else => self.t("The encryption is not ready, so the file was not sent."),
    };
}

/// Gives the worker a copy of an attachment that has loaded.
fn upload(self: *Workspace, room: Inbox.Room, att: ImageCache.StagedAttachment, caption: ?Text) ?u64 {
    const clean_caption: ?Text = if (caption) |cap| blk: {
        const trimmed = std.mem.trim(u8, cap, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Left out if there is no memory for it, as the file matters more.
    const called: Mentions.Called = if (clean_caption) |text| Mentions.called(arena.allocator(), self.peopleIn(arena.allocator(), room, ""), text, "") catch .{} else .{};
    const id = self.worker.submit(.{ .send_media = .{
        .room_id = room.id,
        .path = att.path,
        .bytes = att.bytes,
        .msgtype = att.msgtype,
        .content_type = att.content_type,
        .caption = clean_caption,
        .mentions = called.user_ids,
        .width = att.width,
        .height = att.height,
        .duration_ms = if (att.voice) |voice| voice.duration_ms else att.duration_ms,
        .cover = if (att.msgtype == .video) att.picture else null,
        .waveform = if (att.voice) |voice| voice.waveform else null,
    } }) orelse return null;
    self.trackTransfer(id, .upload, att.filename, null, .ofRoom(room.id));
    self.unmark(room.id);
    return id;
}

/// Whom a text to this room can mention. Only the open room has roles.
fn peopleIn(self: *Workspace, a: std.mem.Allocator, room: Inbox.Room, me: Text) Mentions.People {
    const found = self.moderation.state();
    const is_open = if (found) |state| std.mem.eql(u8, state.room_id, room.id) else false;
    return .of(a, room.members, me, if (is_open) found else null, &self.message_actions.open_user);
}

fn sendSticker(self: *Workspace, room: Inbox.Room, image: Inbox.Emotes.Image) void {
    if (self.uploadRefusal(room)) |text| return self.setStagedNotice(text);
    const id = self.worker.submit(.{
        .send_media = .{
            .room_id = room.id,
            .path = "sticker",
            .sticker = image.url,
            .msgtype = .image,
            .content_type = image.mimetype orelse "",
            .size = image.size,
            // Its name in a message, not of a file.
            .caption = image.body,
            .width = image.w,
            .height = image.h,
        },
    }) orelse return self.setStagedNotice(self.t("Could not send the sticker."));
    self.trackTransfer(id, .upload, image.body, null, .ofRoom(room.id));
    self.unmark(room.id);
    self.follow_sent = true;
}

/// Sends the attachment with the draft as its caption, which stays if that does not work. A voice
/// message has none, as others show only its sound, so the draft stays too.
fn sendWithDraft(self: *Workspace, room: Inbox.Room, draft: *Draft) void {
    if (self.staged_attachment.?.voice != null) {
        _ = self.sendStagedAttachment(room, null);
        return;
    }
    if (self.sendStagedAttachment(room, draft.buffer.text()) == null and !self.isSending()) return;
    draft.buffer.set("");
    self.clearLocalTyping(room.id);
    self.send_error = false;
}

/// Sends what was typed, or does what it says if it is a slash command.
fn sendTyped(self: *Workspace, c: *ui.Context, io: std.Io, room: Inbox.Room, draft: *Draft) void {
    self.send_error = false;
    const text = draft.buffer.text();
    const parsed = SlashCommands.parse(c.alloc(), room.id, text) catch {
        self.send_error = true;
        return;
    };
    switch (parsed) {
        .message => |message| {
            self.send_error = !self.sendMessage(c, io, room, message);
            if (self.send_error) return;
        },
        .request => |request| {
            const id = self.submitFrom(.ofRoom(room.id), request) orelse return self.setStagedNotice(self.t("Could not start the command."));
            // Joining goes on like from anywhere else, and opens the room.
            if (request != .join_room) self.commands.put(gpa, id, {}) catch {};
        },
        .leave => {
            if (!self.worker.ready) return self.setStagedNotice(self.t("You cannot leave the room while you are offline."));
            self.room_menu.askLeave(c, room.id, c.rects.get(draft.buffer.last_id));
        },
        .help => self.slash.help = true,
        .location => |typed| {
            if (!self.canPoll()) return self.setStagedNotice(self.t("You cannot share a location here yet."));
            self.locations.create(c, room.id, typed);
        },
        .usage => |command| return self.setStagedNotice(self.fmt(c, "Usage: {s}", .{command.usage()})),
        .unknown => |name| return self.setStagedNotice(self.fmt(c, "Unknown command /{s}. Type /help or start with // to send a slash.", .{design.clipTo(name, 40)})),
        .too_long => return self.setStagedNotice(self.t("This text is too long for that command.")),
    }
    if (parsed != .help) self.slash.help = false;
    draft.buffer.set("");
    self.clearLocalTyping(room.id);
    self.setStagedNotice(null);
}

fn sendMessage(self: *Workspace, c: *ui.Context, io: std.Io, room: Inbox.Room, typed: Echoes.Outgoing) bool {
    var message = typed;
    // What a command wrote stays as it is.
    if (self.message_actions.env) |env| message.style.mentions = (Mentions.called(c.alloc(), env.people, message.body, "") catch Mentions.Called{}).user_ids;
    if (message.style.html == null) message.style.html = Markdown.author(c.alloc(), message.body, Inbox.Emotes.emojis(c.alloc(), &self.packsIn(c.alloc(), room)) catch &.{}, message.style.msgtype == .emote) catch null;
    if (!self.echoes.send(io, &self.worker, room.id, message)) return false;
    self.follow_sent = true;
    self.unmark(room.id);
    return true;
}

/// Shows the form for a new thread.
fn beginThread(self: *Workspace, c: *ui.Context) void {
    self.setActiveThreadRoot(null);
    self.threads.restart(true);
    self.openSide(c, .threads);
    self.threads.name.focus();
}

/// Sends the name of a new thread to the room. The first message stays in the draft until the server
/// has the name, which is the root that it answers.
fn createThread(self: *Workspace, c: *ui.Context, io: std.Io, room: Inbox.Room) void {
    const entry = self.threadDraft(room.id, new_thread) catch return;
    const text = entry.draft.buffer.text();
    const name = c.alloc().dupe(u8, self.threads.nameFor(text)) catch return;
    const html = Inbox.Message.threadHtml(c.alloc(), name) catch return;
    self.threads.create_failed = name.len == 0 or SlashCommands.isCommand(text) or !self.sendMessage(c, io, room, .{ .body = name, .style = .{ .html = html } });
    if (!self.threads.create_failed) self.threads.expect(self.shown_messages, self.message_actions.env.?.me, room.id, self.echoes.sent.getLast().transaction_id, name);
}

/// Goes on with a new thread whose name the server has.
fn beginAnswers(self: *Workspace, c: *ui.Context, room_id: Text, root: Text) void {
    // The user may have moved on.
    const is_watched = self.showsSide(c, .threads) and self.active_thread_root == null and self.threads.is_creating;
    self.threads.restart(false);
    self.threads.name.set("");
    c.changed = true;
    {
        const from = self.threadDraft(room_id, new_thread) catch return;
        const text = from.draft.buffer.text();
        if (text.len > 0 and self.message_actions.answer(root, text)) from.draft.buffer.set("");
    }
    // First the one that may be new, which moves the others.
    const to = self.threadDraft(room_id, root) catch return;
    const from = self.threadDraft(room_id, new_thread) catch return;
    if (from.draft.buffer.text().len > 0) {
        to.draft.buffer.set(from.draft.buffer.text());
        from.draft.buffer.set("");
    }
    if (!is_watched) return;
    self.setActiveThreadRoot(root);
    to.draft.buffer.focus();
}

fn openThread(self: *Workspace, c: *ui.Context, root: Text) void {
    self.setActiveThreadRoot(root);
    self.openSide(c, .threads);
}

/// Takes over the picture of the attachment once it is read, also behind another page.
fn settleAttachment(self: *Workspace, c: *ui.Context, room: Inbox.Room) void {
    self.returnCaption(c, room.id);
    const att = if (self.staged_attachment) |*staged| staged else return;
    if (att.poll()) {
        c.animating = true;
        return;
    }
    if (!att.converted) if (att.preview()) |bytes| if (ui.imageSize(c, stagedKey(c, att.id), bytes)) |size| {
        att.width = @trunc(size.w);
        att.height = @trunc(size.h);
    };
    if (!att.is_sent) return;
    att.is_sent = false;
    if (self.sendStagedAttachment(room, self.held_caption) != null) self.setHeldCaption(null);
    c.changed = true;
}

fn stagedKey(c: *ui.Context, id: u64) Text {
    return c.print("staged:{d}", .{id});
}

fn setNotifyMode(self: *Workspace, room: Text, mode: Inbox.PushRules.Mode, place: Notice.Place) void {
    const id = self.submitFrom(place, .{ .set_room_notifications = .{ .room_id = room, .mode = mode } }) orelse
        return self.setNotice(place, .failed, self.t("Could not change notifications."));
    self.echoes.setMode(room, mode, id);
}

/// `place` is where a failure is told, or null to keep quiet.
fn setMarked(self: *Workspace, room: Text, unread: bool, place: ?Notice.Place) void {
    const request: Inbox.Action.Request = .{ .set_marked_unread = .{ .room_id = room, .unread = unread } };
    const id = (if (place) |p| self.submitFrom(p, request) else self.worker.submit(request)) orelse {
        if (place) |p| self.setNotice(p, .failed, self.t("Could not mark the room."));
        return;
    };
    if (place == null) self.submitSilentAction(id);
    self.echoes.setMarked(room, unread, id);
}

/// The user opened the room or wrote in it, so it is not unread any more.
fn unmark(self: *Workspace, id: Text) void {
    for (self.worker.rooms.items) |room| {
        if (std.mem.eql(u8, room.id, id) and self.echoes.isMarked(room)) return self.setMarked(id, false, null);
    }
}

/// As `unmark`, except for the room that the user marked while looking at it.
fn opened(self: *Workspace, id: Text) void {
    if (!self.marked_here or !std.mem.eql(u8, self.selected orelse "", id)) self.unmark(id);
}

/// Goes to the room that replaced another one, and joins it first if need be.
fn followTo(self: *Workspace, rooms: []const Inbox.Room, room: Inbox.Room) void {
    const next = room.tombstone.?.replacement.?;
    if (findRoom(rooms, next) != null) return self.goToRoom(next);
    if (self.follow_action_id != null) return;
    const via: []const Text = if (room.tombstone.?.server) |server| &.{server} else &.{};
    self.follow_action_id = self.submitFrom(.ofRoom(room.id), .{ .join_room = .{ .room = next, .via = via } });
    if (self.follow_action_id == null) self.setNotice(.ofRoom(room.id), .failed, self.t("Could not join the new room."));
}

fn awaitRoom(self: *Workspace, id: Text) void {
    const copy = gpa.dupe(u8, id) catch return;
    if (self.awaited) |old| gpa.free(old);
    self.awaited = copy;
}

/// Tells a failure of `request` at `place`, whatever is open by then.
pub fn submitFrom(self: *Workspace, place: Notice.Place, request: Inbox.Action.Request) ?u64 {
    const id = self.worker.submit(request) orelse return null;
    self.action_places.put(gpa, id, place) catch {};
    return id;
}

/// The custom emojis and stickers that can be used in a room, also those of the Spaces it is in.
fn packsIn(self: *const Workspace, a: std.mem.Allocator, room: Inbox.Room) [3][]const Inbox.Emotes.Pack {
    var of_spaces: std.ArrayList(Inbox.Emotes.Pack) = .empty;
    for (self.worker.rooms.spaces) |space| if (space.contains(room.id)) of_spaces.appendSlice(a, space.room.packs) catch {};
    return .{ self.worker.rooms.packs, room.packs, of_spaces.items };
}

fn submitSilentAction(self: *Workspace, id: ?u64) void {
    if (id) |aid| self.silent_action_ids.put(gpa, aid, {}) catch {};
}

fn clearBuffers(self: *Workspace, io: std.Io, c: ?*ui.Context) void {
    // First of all: nothing captures from here on. A frame that was built already may have its pictures.
    if (c) |ctx| if (self.calls.tracks.items.len > 0 or self.rtc != null and self.rtc.?.pictures.current.items.len > 0) {
        ctx.changed = true;
    };
    if (self.rtc) |*host| {
        host.signOut(wallMs(io));
        host.deinit();
        self.rtc = null;
        // It gave back all pictures, and the engine stops right below.
        self.calls.is_lent = false;
    }
    self.calls.deinit(io);
    self.playback.deinit();
    self.search.deinit();
    if (c) |ctx| purgeEditId(ctx, self.find.query.last_id);
    self.find.deinit();
    self.link_device.close(io);
    // Its job reads with the crypto of the worker.
    self.export_chat.close(io);
    self.commands.deinit(gpa);
    self.commands = .empty;
    self.spelling.close(io);
    if (c) |ctx| for (self.settings.feedback.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
    self.settings.feedback.close();
    if (c) |ctx| ctx.selection.clear();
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
        purgeEditId(ctx, self.settings.devices.new_name.last_id);
        purgeEditId(ctx, self.settings.query.last_id);
        purgeEditId(ctx, self.remove_devices.password.last_id);
        for (self.account_security.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        purgeEditId(ctx, self.presence.message.last_id);
        purgeEditId(ctx, self.new_message.search.query.last_id);
        purgeEditId(ctx, self.invite.search.query.last_id);
        purgeEditId(ctx, self.sections.name.last_id);
        for (self.spaces.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        for (self.create.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        for (self.polls.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        for (self.locations.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        purgeEditId(ctx, self.report.reason.last_id);
        purgeEditId(ctx, self.threads.draft.last_id);
        purgeEditId(ctx, self.threads.name.last_id);
        for (self.setup.buffers()) |buffer| purgeEditId(ctx, buffer.last_id);
        var seen_iter = self.seen_edit_ids.keyIterator();
        while (seen_iter.next()) |id| purgeEditId(ctx, id.*);
        var scroll_iter = self.seen_scroll_ids.keyIterator();
        while (scroll_iter.next()) |id| purgeScrollId(ctx, id.*);
    }
    // After its fields are forgotten, as this clears their IDs.
    self.settings.deinit();
    self.seen_edit_ids.deinit(gpa);
    self.seen_scroll_ids.deinit(gpa);
    var rs_iter = self.room_states.iterator();
    while (rs_iter.next()) |entry| {
        if (c) |ctx| purgeScrollId(ctx, entry.value_ptr.scroll_id);
        entry.value_ptr.deinit(c);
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
    for (self.transfers.items) |*transfer| transfer.deinit();
    self.transfers.deinit(gpa);
    self.auto_fetched.deinit(gpa);
    self.clearStagedAttachment();
    self.voices.deinit();
    self.setHeldCaption(null);
    if (self.staged_notice) |n| gpa.free(n);
    if (self.active_thread_root) |transfer| gpa.free(transfer);
    self.image_cache.deinit();
    self.picture_viewer.deinit();
    self.avatars.deinit();
    self.math.deinit();
    self.link_previews.deinit();
    self.link.clear();
    self.new_message.deinit();
    self.invite.deinit();
    self.create.deinit();
    self.polls.deinit();
    self.locations.deinit();
    self.report.deinit();
    self.source.close();
    self.profile.deinit();
    if (c) |ctx| purgeEditId(ctx, self.pack_editor.name.last_id);
    self.pack_editor.deinit();
    // What NanoUI drew can come from encrypted rooms. It is wiped once its sources are gone, as
    // NanoUI decodes again what is still shown, and in a new frame, which wipes the GPU's copy.
    if (c) |ctx| {
        ui.forgetPictures(ctx);
        ctx.frameIn(0);
    }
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
    if (self.inspected_devices) |*devs| devs.deinit();
    self.own_devices.deinit();
    self.remove_devices.deinit();
    self.account_security.deinit();
    self.contacts.deinit();
    self.presence.deinit();
    self.verification.deinit();
    if (self.pending_select) |id| gpa.free(id);
    if (self.pending_person) |pending| {
        gpa.free(pending.room);
        gpa.free(pending.user);
    }
    self.clearDragOrigin();
    var unlink_iter = self.pending_unlinks.valueIterator();
    while (unlink_iter.next()) |pending| pending.deinit();
    self.pending_unlinks.deinit(gpa);
    self.create_menu.deinit();
    if (self.awaited) |id| gpa.free(id);
    if (self.selected) |id| gpa.free(id);
    if (self.space_id) |id| gpa.free(id);
    self.clearSpaceTrail();
    self.space_trail.deinit(gpa);
    var last_iter = self.last_space_room.iterator();
    while (last_iter.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.*);
    }
    self.last_space_room.deinit(gpa);
    self.clearNotice();
    for (self.waiting_failures.items) |notice| gpa.free(notice.text);
    self.waiting_failures.deinit(gpa);
    self.action_places.deinit(gpa);
    self.query.deinit();
    self.overlay_query.deinit();
    self.command_query.deinit();
    self.invite_input.deinit();
    self.spaces.deinit();
    self.invites.deinit();
    if (self.invite_open) |id| gpa.free(id);
    self.threads.deinit(gpa);
    self.message_actions.deinit();
    self.setup.deinit();
    self.echoes.deinit();
    self.dropPages();
    self.pages.deinit(gpa);
    self.moderation.deinit();
    self.room_menu.deinit();
    self.sections.deinit();
    if (self.managed_id) |id| gpa.free(id);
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
    const calls = self.calls;
    // Closed, with what belongs to this computer.
    const spelling = self.spelling;
    const math = self.math;
    self.* = .{
        .session_generation = next_gen,
        .customization = saved_cust,
        .staged_count = staged,
        .notifications = kept,
        .calls = calls,
        .spelling = spelling,
        .math = math,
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
    c.selection.clear();
    // It was meant for the room it was attached in.
    if (!std.mem.eql(u8, self.selected orelse "", id orelse "")) {
        // The call goes on beside the other room.
        self.calls.is_full = false;
        self.side_page = false;
        self.show_call = false;
        self.show_messages = !self.settings.calls.open_voice_view;
        self.voices.finish();
        if (self.staged_attachment) |att| if (att.voice != null) if (self.selected) |old| {
            self.voices.keep(old, att, false);
            self.staged_attachment = null;
        };
        self.clearStagedAttachment();
        self.leaveCaption();
        self.setStagedNotice(null);
        self.playback.stop();
        self.find.roomChanged();
        self.slash = .{};
        self.marked_here = false;
        if (self.awaited) |old| gpa.free(old);
        self.awaited = null;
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
    if (self.inspected_devices) |*devs| devs.deinit();
    self.inspected_devices = null;
    self.send_error = false;
    self.attachment_notice = false;
    self.setStagedNotice(null);
    self.setActiveThreadRoot(null);
    self.threads.roomChanged();
    self.message_actions.roomChanged();
    self.pressed = null;
    self.moderation.roomChanged();
}

fn clearSpaceTrail(self: *Workspace) void {
    for (self.space_trail.items) |id| gpa.free(id);
    self.space_trail.clearRetainingCapacity();
}

const SpaceNav = enum { navigate, back };

/// Filters the room list to a Space, or to nothing for Home. A listing in flight is forgotten.
fn selectSpace(self: *Workspace, id: ?Text) void {
    self.selectSpaceMode(id, .navigate);
}

fn selectSpaceMode(self: *Workspace, id: ?Text, mode: SpaceNav) void {
    const next = if (id) |key| gpa.dupe(u8, key) catch return else null;
    if (next) |new_id| {
        switch (mode) {
            .back => {
                if (self.space_trail.items.len > 0 and std.mem.eql(u8, self.space_trail.items[self.space_trail.items.len - 1], new_id)) {
                    gpa.free(self.space_trail.pop().?);
                } else self.clearSpaceTrail();
            },
            .navigate => {
                const is_child = if (self.space_id) |prev| blk: {
                    if (std.mem.eql(u8, prev, new_id)) break :blk false;
                    const current = findSpace(self.worker.rooms.spaces, prev) orelse break :blk false;
                    if (!current.lists(new_id)) break :blk false;
                    if (findSpace(self.worker.rooms.spaces, new_id)) |target| {
                        if (target.top_level) break :blk false;
                    }
                    break :blk true;
                } else false;
                if (is_child) {
                    const prev = self.space_id.?;
                    if (self.space_trail.items.len >= 32) gpa.free(self.space_trail.orderedRemove(0));
                    if (self.space_trail.append(gpa, prev)) |_| {
                        self.space_id = next;
                        self.room_filter = .all;
                        self.spaces.leave();
                        if (self.action_notice) |notice| if (notice.seen and notice.place == .spaces) self.clearNotice();
                        return;
                    } else |_| {}
                } else self.clearSpaceTrail();
            },
        }
    } else self.clearSpaceTrail();
    if (self.space_id) |old| gpa.free(old);
    self.space_id = next;
    if (next != null) self.room_filter = .all;
    self.spaces.leave();
    if (self.action_notice) |notice| if (notice.seen and notice.place == .spaces) self.clearNotice();
}

/// Leaves the Space and its overview for the conversation. The room list shows all rooms again.
fn leaveSpace(self: *Workspace, c: *ui.Context) void {
    if (self.space_id != null) self.selectSpace(null);
    if (self.main_view == .space_overview) self.main_view = .timeline;
    c.changed = true;
}

fn findSpace(spaces: []const Inbox.Space, id: ?Text) ?Inbox.Space {
    const key = id orelse return null;
    for (spaces) |space| if (std.mem.eql(u8, space.id, key)) return space;
    return null;
}

/// The first letters of the first two words.
fn findRoom(rooms: []const Inbox.Room, id: Text) ?Inbox.Room {
    for (rooms) |room| if (std.mem.eql(u8, room.id, id)) return room;
    return null;
}

pub fn monogram(c: *ui.Context, title: Text) Text {
    var words = std.mem.tokenizeAny(u8, design.clip(title), " ");
    const first = initial(words.next() orelse return "#");
    return c.print("{s}{s}", .{ first, if (words.next()) |word| initial(word) else "" });
}

fn renderSectionDivider(c: *ui.Context, sys: design.System, label: Text, emphasized: bool, mention_color: ui.Color) void {
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10).py(12);
    defer bar.end();
    ui.div(c).grow().h(1).bg(if (emphasized) mention_color else c.theme.border).end();
    ui.text(c, label, .{
        .size = sys.size(.caption),
        .weight = if (emphasized) .semibold else .medium,
        .color = if (emphasized) mention_color else c.theme.muted,
    });
    ui.div(c).grow().h(1).bg(if (emphasized) mention_color else c.theme.border).end();
}

fn queueSelect(self: *Workspace, id: Text) void {
    const copy = gpa.dupe(u8, id) catch return;
    if (self.pending_select) |old| gpa.free(old);
    self.pending_select = copy;
    self.pending_call_view = false;
}

/// Layout can take the timeline to its end or away from it, after "Jump to latest" was drawn or not.
pub fn afterFrame(self: *Workspace, c: *ui.Context) void {
    self.playback.afterFrame(c);
    // The composer grew under the picture of a call.
    if (self.calls.isShown() and !self.calls.is_full) if (c.rects.get(self.composer_id)) |rect| {
        if (self.main_view == .timeline and self.call_overlay.covers(c, rect)) c.frameIn(0);
    };
    if (self.main_view != .timeline) return;
    const rs = self.room_states.getPtr(self.selected orelse return) orelse return;
    if (rs.list.following() != rs.following) c.frameIn(0);
    self.reader.setPinnedMinPos(rs.pinnedMinPos());
}

/// How far from the top, in points, older messages start to load.
const history_lead = 900;

/// Events such as state changes show nothing. After this many loads in a row without a message, the
/// next one needs a click, or a room full of them would load all its history at once.
const max_empty_loads = 5;
/// If the server does not say when to ask it again.
const history_retry_ms = 30_000;

/// Loads the messages before the shown ones, from the cache first and then from the server.
fn loadHistory(self: *Workspace, c: *ui.Context, room_id: Text) void {
    if (!self.reader.loadOlder()) {
        if (!self.reader.has_server_gap or self.backfill_action_id != null) return;
        self.history_failed = null;
        self.backfill_action_id = self.worker.backfillRoom(room_id) orelse return;
        // The top of the timeline tells how it goes.
        self.submitSilentAction(self.backfill_action_id);
    }
    c.changed = true;
}

/// The bar over the timeline, if it is open, and the rows that match.
fn viewFind(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, rows: *const TimelineRows, messages: []const Inbox.Message, members: []const Inbox.RoomMember, top: ?usize) TimelineFind.Found {
    if (!self.find.is_open) return .{};
    const found = self.find.update(c.alloc(), rows, messages, members, top);
    const chosen = self.find.view(c, sys, rows, found);
    self.trackEditId(self.find.query.last_id);
    switch (chosen) {
        .none => {},
        .close => self.closeFind(c),
        .all_rooms => {
            self.search.prepare(io, &self.worker, self.find.query.text());
            self.closeFind(c);
            self.openSearch(c);
        },
    }
    return found;
}

pub fn viewTimeline(self: *Workspace, c: *ui.Context, io: std.Io, room: Inbox.Room, messages: []const Inbox.Message, allow_load_older: bool, current_user: ?Text) void {
    const sys = self.system orelse design.presets[0].withCustomization(self.customization);
    const mention_color = sys.tokens.mention;
    // While switching rooms, doing an initial load, or recovering from a failed initial read,
    // keep the placeholder outside the room's `scrollBox` so NanoUI never clamps the room's
    // saved scroll offset to 0 or wipes its unread watermark.
    // A room that is known to miss history stays, or each sync would take its link away.
    const is_reading = (self.reader.job != null or self.reader.dirty) and !self.reader.has_server_gap;
    // Before the first read, a text on its way does not count as the content of the room.
    const nothing_read = messages.len == 0 or (self.reader.finished == 0 and self.reader.messages.items.len == 0);
    if (allow_load_older and nothing_read and (is_reading or self.reader.failed)) {
        // The bar keeps the keyboard meanwhile.
        _ = self.viewFind(c, io, sys, &.{}, &.{}, &.{}, null);
        const loading = ui.div(c).column().wFull().grow().p(22);
        if (!self.reader.failed) {
            ui.text(c, self.t("Loading messages…"), .{ .color = c.theme.muted });
        }
        loading.end();
        return;
    }

    const rs: *RoomState = self.roomStateEntryAlloc(room.id) catch return;
    if (!self.reader.loading_older and !self.reader.failed and allow_load_older) rs.loaded_limit = self.reader.limit;

    if (self.follow_sent) {
        self.follow_sent = false;
        rs.list.scrollToEnd(c);
    }
    rs.following = rs.list.following();

    const show_load_older = allow_load_older and (self.reader.has_older or self.reader.loading_older);
    const has_server_gap = allow_load_older and self.reader.has_server_gap;
    const bar = show_load_older or (allow_load_older and
        (has_server_gap or (rs.loaded_limit > Inbox.Reader.default_page_size and messages.len > 0)));

    // Unread tracking by monotonic synced SQLite `position` (survives reconciliation and window
    // eviction, and never counts local outbox echoes or the user's own sends as unread).
    if (messages.len == 0 and (!allow_load_older or (!self.reader.dirty and self.reader.job == null and !self.reader.failed))) {
        rs.has_seen_messages = false;
        rs.last_seen_pos = null;
    }
    const all_seen = messages.len > 0 and (!rs.has_seen_messages or rs.following);
    rs.rows.update(.{
        .messages = messages,
        .bar = bar,
        .note = messages.len == 0 and !self.reader.failed,
        .clock = sys.chat.clock,
        .grouped = sys.chat.grouped,
        // Where only messages on their way were seen, every synced one is new.
        .seen = if (all_seen) null else rs.last_seen_pos orelse std.math.minInt(i64),
        .me = current_user,
    });
    if (all_seen) {
        rs.has_seen_messages = true;
        rs.last_seen_pos = rs.rows.newest orelse rs.last_seen_pos;
    }
    rs.unread_below_count = rs.rows.new;

    // A search result that is loaded by now.
    if (self.search.jump) |*jump| if (!jump.done) if (rs.rows.find(messages, jump.event_id)) |index| {
        rs.list.scrollToKey(c, rs.rows.keys.items[index], 60);
        jump.done = true;
    };
    const found = self.viewFind(c, io, sys, &rs.rows, messages, room.members, rs.list.top());
    if (self.find.jump) |key| rs.list.scrollToKey(c, key, 60);
    self.find.jump = null;

    ui.key(c, c.print("timeline:{d}:{s}", .{ self.session_generation, room.id }));
    const list_padding: f32 = if (c.size.w < design.space.compact_breakpoint) 14 else 20;
    const side = self.readingMargin(c, list_padding);
    var rows = ui.virtualList(c, &rs.list, .{
        .keys = rs.rows.keys.items,
        .estimate = 60,
        .padding = .{ .left = side, .right = side, .top = list_padding, .bottom = list_padding },
        .follow_end = true,
        .lead = @intFromBool(bar),
    });
    rs.scroll_id = rows.id;
    const last_box = c.rects.get(rows.id);
    if (last_box) |box| self.column_w = @max(140, box.w - 2 * side - @as(f32, if (sys.chat.avatars) 34 + 12 else 0));

    const msg_gap = self.customization.density.messageGap();
    const grp_gap = self.customization.density.groupGap();
    const body_size = sys.size(.message);
    const env = self.message_actions.env;
    const members = if (env) |e| e.members else &sample_people;
    const readers: std.AutoHashMapUnmanaged(usize, []const Text) = if (env == null) .empty else SeenBy.place(c.alloc(), rs.rows.rows.items, messages, self.worker.receipts.of(room.id), self.worker.rooms.ignored) catch .empty;
    while (rows.next()) |row_index| {
        const planned = rs.rows.rows.items[row_index];
        const m = messages[
            planned.message orelse {
                if (!bar or row_index > 0) {
                    OnboardingEmpty.noMessages(c, sys, room.title, room.encrypted, has_server_gap);
                    continue;
                }
                const top_bar = ui.div(c).row().wFull().h(36).itemsCenter().justifyCenter().pb(6);
                defer top_bar.end();
                // It stays once the beginning is reached, so that nothing below it moves.
                if (self.reader.loading_older) {
                    ui.text(c, self.t("Loading older messages…"), .{ .size = sys.size(.body), .color = c.theme.muted });
                } else if (!show_load_older and !has_server_gap) {
                    ui.text(c, self.t("Start of the stored history"), .{ .size = sys.size(.label), .color = c.theme.muted });
                } else if (!show_load_older and self.backfill_action_id != null) {
                    ui.text(c, self.t("Loading earlier messages…"), .{ .size = sys.size(.body), .color = c.theme.muted });
                } else if (design.link(c, sys, if (show_load_older) self.t("Load older messages") else self.t("Load earlier messages"))) {
                    rs.empty_loads = 0;
                    self.loadHistory(c, room.id);
                }
                continue;
            }
        ];
        if (planned.day) |day| renderSectionDivider(c, sys, sys.dayText(c, day), false, mention_color);
        if (planned.unread) renderSectionDivider(c, sys, self.t("New messages"), true, mention_color);

        const first = row_index == @intFromBool(bar);
        const top_pad: f32 = if (first or planned.day != null or planned.unread) 0 else if (planned.grouped) grp_gap else msg_gap;
        var item = ui.div(c).column().wFull().pt(top_pad);
        if (self.search.isTarget(m.event_id)) item = item.bg(c.theme.surface_hover);
        // The border tells the chosen one apart without its color.
        switch (found.mark(row_index)) {
            .none => {},
            .match => item = item.bg(sys.tokens.warning.alpha(0.10)),
            .active => item = item.bg(sys.tokens.warning.alpha(0.22)).border(sys.tokens.warning).borderW(2).rounded(sys.radius_sm),
        }
        if (m.pin) |pin| {
            self.viewPin(c, sys, room.id, members, messages, m, pin);
            if (readers.get(row_index)) |users| SeenBy.view(c, sys, &self.avatars, members, users);
            item.end();
            continue;
        }
        if (m.call) |card| {
            if (CallCard.view(c, sys, card, m.sender, design.personName(c, members, m.sender), sys.chat.clock.time(c, m), self.callee(room) != null and !self.calls.call.isLive())) self.calls.place(room.id, self.callee(room).?, card.video);
            if (readers.get(row_index)) |users| SeenBy.view(c, sys, &self.avatars, members, users);
            item.end();
            continue;
        }
        if (m.starts_thread and !m.redacted) {
            self.viewThreadStart(c, sys, members, m, if (last_box) |r| r.y else null);
            if (readers.get(row_index)) |users| SeenBy.view(c, sys, &self.avatars, members, users);
            item.end();
            continue;
        }
        var whole = ui.div(c).column().wFull();
        if (env) |e| if (MessageActions.mentionsUser(e, m)) design.mentionMark(c, sys, &whole);
        if (m.reply_to) |reply| if (ReplyLine.view(c, sys, members, if (env != null) &self.avatars else null, reply, 34, 12)) {
            self.search.startJump(room.id, reply.event_id);
            c.changed = true;
        };
        const row = ui.div(c).row().wFull().gap(12);
        if (!planned.grouped) {
            const name = design.personName(c, members, m.sender);
            if (sys.chat.avatars) {
                const avatar = ui.div(c).size(34, 34).rounded(sys.radius).bg(c.theme.surface_hover).border(c.theme.border).borderW(1).center().control();
                const hit = c.interact(avatar.index, .{});
                // The name beside it does the same.
                ui.access.hide(c, avatar.index);
                self.avatars.view(c, avatar, m.sender, initial(name), 34, sys.radius, 12);
                avatar.end();
                if (hit.clicked) self.moderation.open(c, m.sender);
                if (ContextMenu.asked(c, avatar)) |at| self.moderation.person_menu.open(c, m.sender, at);
            }
            const block = ui.div(c).column().grow();
            const meta = ui.div(c).row().wFull().itemsCenter().gap(8);
            ui.key(c, "sender");
            const author_style = sys.people.styleOf(m.sender);
            const name_color = sys.roleColor(author_style.color);
            const sender = ui.div(c).row().h(design.space.target_min).itemsCenter().gap(5).control();
            const sender_hit = c.interact(sender.index, .{ .focusable = true });
            c.addA11y(sender.index, .button, name, "", false, true);
            if (author_style.icon) |kind| design.icon(c, Moderation.roleIconKind(kind), 13, if (author_style.color != null) name_color else c.theme.muted);
            ui.text(c, name, .{ .size = sys.size(.body), .weight = .semibold, .color = name_color, .truncate = .ellipsis });
            sender.end();
            if (sender_hit.clicked) self.moderation.open(c, m.sender);
            if (ContextMenu.asked(c, sender)) |at| self.moderation.person_menu.open(c, m.sender, at);
            const status_label = switch (m.delivery) {
                .synced => sys.chat.clock.time(c, m),
                .pending => self.t("Sending…"),
                .queued_offline => self.t("Queued offline"),
                .sent => self.t("Sent"),
                // Under the message, with what can be done.
                .failed => "",
            };
            if (status_label.len > 0) ui.text(c, status_label, .{ .size = sys.size(.caption), .color = c.theme.muted });
            if (m.edited and !m.redacted) {
                ui.text(c, self.t("(edited)"), .{ .size = sys.size(.caption), .color = c.theme.muted });
            }
            design.trustChip(c, sys, m);
            meta.end();
            ui.key(c, "body");
            const body_wrap = ui.div(c).column().wFull().gap(4);
            rows.hold(body_wrap.index);
            self.renderMessageContent(c, sys, io, room.id, room.encrypted, m, body_size, false);
            if (m.delivery == .failed and self.message_actions.failedMessage(c, sys, m, m.transaction_id != null)) {
                if (self.worker.dismissOutbox(m.transaction_id.?)) c.changed = true;
            }
            body_wrap.end();
            block.end();
        } else {
            if (sys.chat.avatars) ui.div(c).w(34).h(1).end();
            const block = ui.div(c).column().grow();
            ui.key(c, "body");
            const body_wrap = ui.div(c).column().wFull().gap(4);
            rows.hold(body_wrap.index);
            self.renderMessageContent(c, sys, io, room.id, room.encrypted, m, body_size, true);
            body_wrap.end();
            block.end();
        }
        row.end();
        self.message_actions.trigger(c, sys, m);
        self.message_actions.hover(c, sys, whole, m, if (last_box) |r| r.y else null);
        whole.end();
        if (readers.get(row_index)) |users| SeenBy.view(c, sys, &self.avatars, members, users);
        item.end();
    }
    rows.end();
    // Scrolled to the end or away from it just now.
    if (rs.list.following() != rs.following) c.frameIn(0);

    const can_ask = !self.worker.offline and if (self.history_failed) |failed| can_ask: {
        const wait_ms = std.Io.Timestamp.now(io, .awake).durationTo(failed.until).toMilliseconds();
        if (failed.sync < self.worker.syncs and wait_ms > 0) c.frameIn(@as(f32, @floatFromInt(wait_ms)) / 1000);
        break :can_ask failed.sync < self.worker.syncs and wait_ms <= 0;
    } else true;
    rs.more_history = allow_load_older and !self.reader.failed and rs.empty_loads < max_empty_loads and
        (self.reader.has_older or (has_server_gap and can_ask));
    const idle = self.reader.job == null and !self.reader.dirty and self.backfill_action_id == null and !self.search.isJumping();
    // Not while the hand on the scroll bar would pull the older messages into view as they come.
    const held = if (c.scrollbar_drag) |drag| drag.id == rows.id else @abs(c.overscroll.get(rows.id) orelse 0) > 0.05;
    if (rs.more_history and idle and last_box != null and !held and ui.scrollOffset(c, rows.id, .y) < history_lead) {
        rs.empty_loads = if (messages.len > rs.loaded_messages) 0 else rs.empty_loads + 1;
        rs.loaded_messages = messages.len;
        self.loadHistory(c, room.id);
    }

    if (!rs.list.following() and ui.scrollMax(c, rows.id) > 0) {
        // Over the messages, so that they do not move when it comes and goes.
        const edge = ui.div(c).wFull().h(0);
        defer edge.end();
        const jump_bar = ui.div(c).absolute().offset(0, -44).wFull().h(36).layer(1).row().center();
        const jump_label = if (rs.unread_below_count > 0)
            self.fmt(c, "Jump to latest ({d} new)", .{rs.unread_below_count})
        else
            self.t("Jump to latest");
        if (ui.button(c, jump_label, .{ .size = sys.size(.label), .focusable = true }).clicked) rs.list.scrollToEnd(c);
        jump_bar.end();
    }
}

/// Who is typing, below the messages and in line with them. Outside the list, so it also shows
/// while older messages are read.
fn viewTyping(self: *Workspace, c: *ui.Context, sys: design.System, room: Inbox.Room) void {
    var first: ?Text = null;
    var count: usize = 0;
    for (self.worker.roomTyping(room.id)) |user| {
        if (Inbox.Ignored.has(self.worker.rooms.ignored, user)) continue;
        first = first orelse user;
        count += 1;
    }
    const user = first orelse return;
    const name = design.personName(c, room.members, user);
    const padding: f32 = if (c.size.w < design.space.compact_breakpoint) 14 else 20;

    ui.key(c, "ws-typing");
    const row = ui.div(c).row().wFull().itemsCenter().gap(12).px(self.readingMargin(c, padding)).pb(padding);
    defer row.end();
    if (sys.chat.avatars) {
        if (count == 1) {
            const avatar = ui.div(c).size(34, 34).rounded(sys.radius).bg(c.theme.surface_hover).border(c.theme.border).borderW(1).center();
            ui.access.hide(c, avatar.index);
            self.avatars.view(c, avatar, user, initial(name), 34, sys.radius, 12);
            avatar.end();
        } else ui.div(c).size(34, 34).end();
    }
    const label = if (count == 1) sys.fmt(c, "{s} is typing…", .{name}) else sys.fmt(c, "{d} people are typing…", .{count});
    ui.text(c, label, .{ .size = sys.size(.body), .weight = .semibold, .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
}

/// The line in the timeline that says who started which thread, with the way into it.
fn viewThreadStart(self: *Workspace, c: *ui.Context, sys: design.System, members: []const Inbox.RoomMember, m: Inbox.Message, top: ?f32) void {
    const tk = sys.tokens;
    ui.key(c, "thread-start");
    var row = ui.div(c).row().wFull().gap(12);
    defer row.end();
    if (self.message_actions.env) |env| if (MessageActions.mentionsUser(env, m)) design.mentionMark(c, sys, &row);
    const mark = ui.div(c).row().w(if (sys.chat.avatars) 34 else 16).pt(2).justifyCenter();
    design.icon(c, .threads, 16, tk.on_surface_variant);
    mark.end();
    const block = ui.div(c).column().w(0).grow().minW(0).gap(4);
    {
        const line = ui.div(c).row().wFull().gap(6).itemsCenter().wrapRows(4);
        defer line.end();
        const author_style = sys.people.styleOf(m.sender);
        const name_color = sys.roleColor(author_style.color);
        if (author_style.icon) |kind| design.icon(c, Moderation.roleIconKind(kind), 13, if (author_style.color != null) name_color else tk.on_surface_variant);
        const name = design.personName(c, members, m.sender);
        Avatars.mark(c, sys, m.sender, name, 18);
        ui.text(c, name, .{ .size = sys.size(.body), .weight = .semibold, .color = name_color, .truncate = .ellipsis });
        ui.text(c, sys.t("started a thread:"), .{ .size = sys.size(.body), .color = tk.on_surface_variant });
        ui.text(c, design.clipTo(m.body, 200), .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
        const status = switch (m.delivery) {
            .synced => sys.chat.clock.time(c, m),
            .pending => sys.t("Sending…"),
            .queued_offline => sys.t("Queued offline"),
            .sent => sys.t("Sent"),
            .failed => "",
        };
        if (status.len > 0) ui.text(c, status, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        if (m.edited) ui.text(c, sys.t("(edited)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        design.trustChip(c, sys, m);
    }
    self.message_actions.pills(c, sys, m);
    if (self.threads.of(m)) |thread| if (ThreadView.summary(c, sys, members, thread)) self.openThread(c, thread.root_id);
    if (m.delivery == .failed and self.message_actions.failedMessage(c, sys, m, m.transaction_id != null)) {
        if (self.worker.dismissOutbox(m.transaction_id.?)) c.changed = true;
    }
    block.end();
    self.message_actions.trigger(c, sys, m);
    self.message_actions.hover(c, sys, row, m, top);
}

/// The line in the timeline that says who pinned which message.
fn viewPin(self: *Workspace, c: *ui.Context, sys: design.System, room_id: Text, members: []const Inbox.RoomMember, messages: []const Inbox.Message, m: Inbox.Message, pin: Inbox.Message.Pin) void {
    const tk = sys.tokens;
    ui.key(c, "pin-row");
    const row = ui.div(c).row().wFull().gap(12);
    defer row.end();
    const mark = ui.div(c).row().w(if (sys.chat.avatars) 34 else 16).pt(2).justifyCenter();
    design.icon(c, .pin, 16, tk.on_surface_variant);
    mark.end();
    const block = ui.div(c).row().w(0).grow().gap(8).itemsCenter().wrapRows(4);
    defer block.end();
    const name = design.personName(c, members, m.sender);
    Avatars.mark(c, sys, m.sender, name, 18);
    ui.text(c, name, .{ .size = sys.size(.body), .weight = .semibold, .truncate = .ellipsis });
    ui.text(c, if (pin.event_id == null) sys.t("changed the pinned messages.") else sys.t("pinned a message."), .{ .size = sys.size(.body), .color = tk.on_surface_variant });
    ui.text(c, sys.chat.clock.time(c, m), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    if (pin.event_id) |event_id| {
        const target: ?Inbox.Message = for (messages) |known| {
            if (std.mem.eql(u8, known.event_id orelse continue, event_id)) break known;
        } else null;
        if (target) |known| if (!known.redacted) {
            const quote = ui.div(c).maxW(320);
            MessageText.plainText(c, sys, design.clip(known.preview(c.alloc())), .{ .size = sys.size(.body), .color = tk.on_surface_variant, .truncate = .ellipsis });
            quote.end();
        };
        if (design.textLink(c, sys, sys.t("Show message"), .label)) {
            self.search.startJump(room_id, event_id);
            c.changed = true;
        }
    }
    if (design.textLink(c, sys, sys.t("All pinned messages"), .label)) self.openSide(c, .pinned);
}

pub fn initial(name: Text) Text {
    if (name.len == 0) return "#";
    const start: usize = if (name.len > 1 and name[0] == '@') 1 else 0;
    const len = std.unicode.utf8ByteSequenceLength(name[start]) catch return "#";
    return name[start..@min(name.len, start + len)];
}

/// Where a listed room row belongs in the sidebar: a standard/personal section or a child sub-space.
const ListOwner = union(enum) {
    section: Section,
    subspace: usize,

    fn eql(self: ListOwner, other: ListOwner) bool {
        return switch (self) {
            .section => |s| other == .section and s.eql(other.section),
            .subspace => |i| other == .subspace and i == other.subspace,
        };
    }
};

const ListedEntry = struct {
    room: *const Inbox.Room,
    owner: ListOwner,
};

/// The rooms that the list shows, in its order, also those of folded sections. They point into `rooms`.
pub fn listed(self: *Workspace, a: std.mem.Allocator, rooms: []const Inbox.Room, space: ?Inbox.Space) []const *const Inbox.Room {
    return self.listedWithSpaces(a, rooms, self.worker.rooms.spaces, space);
}

fn listedWithSpaces(self: *Workspace, a: std.mem.Allocator, rooms: []const Inbox.Room, spaces: []const Inbox.Space, space: ?Inbox.Space) []const *const Inbox.Room {
    const entries = self.listedEntriesAlloc(a, rooms, spaces, space) catch return &.{};
    const shown = a.alloc(*const Inbox.Room, entries.len) catch return &.{};
    for (shown, entries) |*dst, entry| dst.* = entry.room;
    return shown;
}

fn listedEntries(self: *Workspace, a: std.mem.Allocator, rooms: []const Inbox.Room, spaces: []const Inbox.Space, space: ?Inbox.Space) []const ListedEntry {
    return self.listedEntriesAlloc(a, rooms, spaces, space) catch &.{};
}

/// Direct joined child sub-spaces of `space`, in its `m.space.child` order.
fn childSubSpaces(a: std.mem.Allocator, spaces: []const Inbox.Space, space: ?Inbox.Space) []const Inbox.Space {
    const parent = space orelse return &.{};
    const Item = struct { space: Inbox.Space, order: ?Text, index: usize };
    var found: std.ArrayList(Item) = .empty;
    for (spaces, 0..) |sub, index| {
        if (std.mem.eql(u8, sub.id, parent.id)) continue;
        const link = parent.child(sub.id) orelse continue;
        found.append(a, .{ .space = sub, .order = link.order, .index = index }) catch return &.{};
    }
    if (found.items.len == 0) return &.{};
    std.mem.sortUnstable(Item, found.items, {}, struct {
        fn less(_: void, x: Item, y: Item) bool {
            return switch (Inbox.SpaceChildren.compare(x.order, y.order)) {
                .lt => true,
                .gt => false,
                .eq => x.index < y.index,
            };
        }
    }.less);
    const out = a.alloc(Inbox.Space, found.items.len) catch return &.{};
    for (out, found.items) |*dst, item| dst.* = item.space;
    return out;
}

/// A joined parent Space of `space` when `space` is a sub-space, preferring the parent navigated
/// from when that link still exists.
fn parentSpace(self: *const Workspace, spaces: []const Inbox.Space, space: Inbox.Space) ?Inbox.Space {
    if (space.top_level) return null;
    if (self.space_trail.items.len > 0) {
        const origin_id = self.space_trail.items[self.space_trail.items.len - 1];
        if (!std.mem.eql(u8, origin_id, space.id)) if (findSpace(spaces, origin_id)) |origin| {
            if (origin.lists(space.id)) return origin;
        };
    }
    var first: ?Inbox.Space = null;
    for (spaces) |other| {
        if (std.mem.eql(u8, other.id, space.id) or !other.lists(space.id)) continue;
        if (other.top_level) return other;
        if (first == null) first = other;
    }
    return first;
}

/// Canonical child sub-space index for `room` under `space`, ignoring client-side personal tags so
/// Favourites, Low priority and custom sections act as symlinks without removing rooms from their sub-space.
fn canonicalSubSpace(room: Inbox.Room, space: Inbox.Space, subspaces: []const Inbox.Space) ?usize {
    if (subspaces.len == 0 or Sections.isDirect(room)) return null;
    if (space.lists(room.id)) return null;
    for (subspaces, 0..) |sub, idx| {
        if (sub.contains(room.id)) return idx;
    }
    return null;
}

fn listedEntriesAlloc(self: *Workspace, a: std.mem.Allocator, rooms: []const Inbox.Room, spaces: []const Inbox.Space, space: ?Inbox.Space) ![]const ListedEntry {
    const subspaces = childSubSpaces(a, spaces, space);
    // What the open Space reaches, with the place it gives to its own children.
    var places: std.StringHashMapUnmanaged(?Text) = .empty;
    defer places.deinit(a);
    if (space) |s| {
        try places.ensureTotalCapacity(a, std.math.cast(u32, s.reachable.len) orelse return error.OutOfMemory);
        for (s.reachable) |id| places.putAssumeCapacity(id, null);
        // Backwards, as the first one counts if an ID is there twice.
        var i = s.children.len;
        while (i > 0) {
            i -= 1;
            if (places.getPtr(s.children[i].id)) |place| place.* = s.children[i].order;
        }
    }
    const search = self.query.text();
    var list: std.ArrayList(Listed) = try .initCapacity(a, rooms.len);
    defer list.deinit(a);
    for (rooms, 0..) |*room, index| {
        const place: ?Text = if (space != null) places.get(room.id) orelse continue else null;
        if (!matchesFilter(room, self.room_filter, search)) continue;
        const section: Section = .of(room.*);
        const sub_idx = if (space) |s| canonicalSubSpace(room.*, s, subspaces) else null;
        list.appendAssumeCapacity(.{
            .index = index,
            .section = section,
            .subspace = sub_idx,
            // The favourites are the user's own, so they stay as they are.
            .order = if (room.favourite) null else place,
        });
    }
    const own = self.ownSections(a);
    var out: std.ArrayList(ListedEntry) = .empty;
    var bucket: std.ArrayList(Listed) = .empty;
    defer bucket.deinit(a);
    for (self.settings.sections.all()) |kind| {
        bucket.clearRetainingCapacity();
        for (list.items) |item| if (item.section.kind == kind and (kind != .rooms or item.subspace == null)) {
            try bucket.append(a, item);
        };
        // The rooms come sorted by name, which is all that the others need.
        if (kind == .custom or space != null) std.mem.sortUnstable(Listed, bucket.items, own, Listed.isBefore);
        for (bucket.items) |item| try out.append(a, .{ .room = &rooms[item.index], .owner = .{ .section = item.section } });

        if (kind == .rooms and subspaces.len > 0) {
            for (subspaces, 0..) |sub, sub_idx| {
                bucket.clearRetainingCapacity();
                for (list.items) |item| if (item.subspace == sub_idx) {
                    var copy = item;
                    copy.section = .{ .kind = .rooms };
                    copy.order = if (sub.child(rooms[item.index].id)) |link| link.order else null;
                    try bucket.append(a, copy);
                };
                std.mem.sortUnstable(Listed, bucket.items, own, Listed.isBefore);
                for (bucket.items) |item| try out.append(a, .{ .room = &rooms[item.index], .owner = .{ .subspace = sub_idx } });
            }
        }
    }
    return out.toOwnedSlice(a);
}

/// What sorts a room, which is much smaller than the room.
const Listed = struct {
    index: usize,
    section: Section,
    /// Index into `childSubSpaces` when grouped under a sub-space, or null otherwise.
    subspace: ?usize = null,
    /// Its place in the open Space or sub-space.
    order: ?Text,

    /// For two of the same kind of section.
    fn isBefore(own: []const Inbox.ElementSections.Section, x: Listed, y: Listed) bool {
        switch (Sections.compareTags(own, x.section.tag, y.section.tag)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        // It keeps the order of the names where nothing else tells.
        return switch (Inbox.SpaceChildren.compare(x.order, y.order)) {
            .lt => true,
            .gt => false,
            .eq => x.index < y.index,
        };
    }
};

fn isFiltered(self: *const Workspace) bool {
    return self.room_filter != .all or self.query.text().len > 0;
}

/// Whether the rooms of the section are out of sight. What a filter found never is.
fn isFolded(self: *const Workspace, section: Section) bool {
    return !self.isFiltered() and self.settings.sections.isFolded(section);
}

fn isFoldedSubSpace(self: *const Workspace, id: Text) bool {
    return !self.isFiltered() and self.settings.sections.isFoldedSubSpace(id);
}

fn isEntryFolded(self: *const Workspace, owner: ListOwner, subspaces: []const Inbox.Space) bool {
    return switch (owner) {
        .section => |section| self.isFolded(section),
        .subspace => |idx| self.isFoldedSubSpace(subspaces[idx].id),
    };
}

fn matchesFilter(room: *const Inbox.Room, filter: RoomFilter, search: Text) bool {
    if (search.len > 0 and std.ascii.findIgnoreCase(room.title, search) == null) return false;
    return switch (filter) {
        .all => true,
        .unread => room.isUnread(),
        .direct => Sections.isDirect(room.*),
        .rooms => !Sections.isDirect(room.*),
        .mentions => room.highlight_count > 0,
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
    // The form for the thread has it.
    if (self.threads.refused(text.transaction_id, text.body)) return;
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
        if (act.request == .rtc_task) {
            // The session takes over the answer, which can hold a token.
            if (self.rtc) |*host| {
                act.outcome = null;
                host.complete(act.request.rtc_task.id, if (outcome == .rtc) outcome.rtc else .failed, wallMs(io));
            }
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.calls.complete(&act)) {
            act.deinit();
            idx += 1;
            continue;
        }
        // Nothing that the timeline would have to be read again for.
        if (self.avatars.complete(&act) or self.link_previews.complete(&act) or self.playback.complete(&act)) {
            idx += 1;
            continue;
        }
        // Without it, the emojis are only offered in another order.
        if (act.request == .use_emoji) {
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.presence.complete(&act)) {
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.contacts.complete(&act)) {
            any = true;
            idx += 1;
            continue;
        }
        switch (act.request) {
            .change_password, .deactivate_account, .prove_contact, .add_contact, .remove_contact => {
                self.accountChanged(&act);
                any = true;
                act.deinit();
                idx += 1;
                continue;
            },
            else => {},
        }
        // Before the settings of a room, which take every answer about a picture.
        const made = self.create.complete(&self.worker, &act);
        if (made != .other) {
            var buffer: [256]u8 = undefined;
            switch (made) {
                .unlinked => |failed| if (failed.is_space)
                    self.setNotice(.spaces, .failed, self.locale().bufPrint(&buffer, "Could not add this Space to its parent Space: {s}. Add it from the menu of the Space.", .{self.tr(failed.kind.text())}) catch self.t("Could not add this Space to its parent Space."))
                else
                    self.setNotice(.ofRoom(failed.room), .failed, self.locale().bufPrint(&buffer, "Could not add this room to its Space: {s}. Add it from the menu of the Space.", .{self.tr(failed.kind.text())}) catch self.t("Could not add this room to its Space.")),
                .without_picture => |kind| self.setNotice(.spaces, .failed, self.locale().bufPrint(&buffer, "Could not set the new picture: {s}. Try again in the settings.", .{self.tr(kind.text())}) catch self.t("Could not set the new picture.")),
                else => {},
            }
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.commands.remove(act.id)) {
            if (self.locations.stopping == act.id) self.locations.stopping = null;
            self.commandDone(&act);
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.invite.complete(&act) or self.new_message.complete(&act) or self.moderation.complete(&self.worker, &act) or self.profile.complete(&self.worker, &act) or self.pack_editor.complete(&self.worker, &act)) {
            any = true;
            idx += 1;
            continue;
        }
        if (self.source.complete(act)) {
            any = true;
            idx += 1;
            continue;
        }
        if (act.request == .report_event or act.request == .report_user) {
            const is_told = self.report.complete(&act);
            if (outcome != .failed)
                self.setNotice(self.roomPlace(), .done, self.t("Report sent to the administrators of your homeserver"))
            else if (!is_told) self.failNotice(self.roomPlace(), outcome.failed.kind);
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (act.request == .start_live_location) {
            const place = self.placeOf(act.request);
            if (!self.locations.complete(&act) and outcome == .failed) self.failNotice(place, outcome.failed.kind);
            self.reader.dirty = true;
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (act.request == .send_relation) switch (act.request.send_relation.kind) {
            .poll_start, .poll_edit, .poll_end, .location, .position => {
                const place = self.placeOf(act.request);
                if (!self.polls.complete(&act) and !self.locations.complete(&act) and outcome == .failed) self.failNotice(place, outcome.failed.kind);
                if (outcome != .failed and (act.request.send_relation.kind == .poll_start or act.request.send_relation.kind == .location)) {
                    self.unmark(act.request.send_relation.room_id);
                    if (std.meta.eql(place, self.roomPlace())) self.follow_sent = true;
                }
                self.reader.dirty = true;
                any = true;
                act.deinit();
                idx += 1;
                continue;
            },
            else => {},
        };
        if (act.request == .send_relation or act.request == .redact_event) {
            if (act.request == .send_relation and outcome == .sent) switch (act.request.send_relation.kind) {
                .reply, .thread => self.unmark(act.request.send_relation.room_id),
                .edit, .reaction, .poll_start, .poll_edit, .poll_response, .poll_end, .location, .position => {},
            };
            if (!self.message_actions.complete(io, &self.worker, act)) act.deinit();
            self.reader.dirty = true;
            any = true;
            idx += 1;
            continue;
        }
        if (self.verification.complete(&act)) {
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        if (self.link_device.complete(io, &act)) {
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        const own = self.own_devices.complete(&act);
        if (own != .other) {
            if (own == .failed) self.failNotice(.settings, own.failed);
            any = true;
            idx += 1;
            continue;
        }
        if (act.request == .rename_device or act.request == .remove_devices) {
            self.deviceChanged(&act);
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        // The encryption settings can ask for one too.
        if (outcome == .verification) self.verification.show(outcome.verification.flow_id);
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
        if (self.pending_unlinks.fetchRemove(act.id)) |entry| {
            defer entry.value.deinit();
            if (outcome == .done) {
                const unlink_id = self.submitFrom(entry.value.place, .{ .link_child = .{
                    .space_id = entry.value.space_id,
                    .room_id = entry.value.room_id,
                    .linked = false,
                } });
                self.echoes.rebindChild(act.id, entry.value.space_id, entry.value.room_id, unlink_id);
            }
        }
        if (outcome == .failed and act.request == .set_read_markers) self.echoes.readFailed(act.request.set_read_markers.room_id);
        if (outcome == .failed) self.echoes.failed(act.id) else if (act.request == .set_tag) self.echoes.tagStored(act.id) else if (act.request == .change_section) self.echoes.sectionStored(act.id, self.worker.syncs) else if (act.request == .set_marked_unread) self.echoes.markStored(act.id, self.worker.syncs) else if (act.request == .update_space_children or act.request == .link_child) self.echoes.childrenStored(act.id, self.worker.syncs) else if (act.request == .set_read_markers) {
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
        if (self.leave_action_id == act.id) self.leave_action_id = null;
        const is_follow = self.follow_action_id == act.id;
        if (is_follow) self.follow_action_id = null;
        const is_devices = self.devices_action_id == act.id;
        if (is_devices) self.devices_action_id = null;
        if (self.search.complete(&act)) {
            any = true;
            act.deinit();
            idx += 1;
            continue;
        }
        const completion = self.spaces.complete(&act);
        if (completion != .other) {
            if (completion == .notice) self.setNotice(.spaces, .done, self.tr(completion.notice));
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
        const started = self.action_places.fetchRemove(act.id);
        const place = if (transfer_idx) |ti| self.transfers.items[ti].place else if (started) |entry| entry.value else self.placeOf(act.request);
        // A failure that shows beside what failed needs no notice.
        var is_told = false;
        var moved_action = false;
        if (!is_silent) any = true;
        if (act.request == .set_device_trust) is_told = self.trustChanged(act.request.set_device_trust.user_id, act.request.set_device_trust.device_id, outcome == .done, place);
        switch (outcome) {
            .done => {
                if (transfer_idx) |ti| {
                    const kind = self.transfers.items[ti].kind;
                    var removed = self.transfers.orderedRemove(ti);
                    removed.deinit();
                    if (kind == .save) {
                        self.setNotice(place, .done, self.t("File saved"));
                    }
                } else if (is_invite) {
                    self.invite_input.set("");
                    self.setNotice(place, .done, self.t("Invitation sent"));
                } else if (act.request == .pin_message) {
                    self.setNotice(place, .done, if (act.request.pin_message.pinned) self.t("Message pinned") else self.t("Message unpinned"));
                }
            },
            .backfilled => |b| {
                if (b.saved > 0) {
                    self.reader.dirty = true;
                    self.media_reader.dirty = true;
                }
            },
            .room_id => |rid| if (is_follow) self.awaitRoom(rid) else {
                self.queueSelect(rid);
                self.setNotice(place, .done, self.t("Joined room"));
            },
            // Another person may have been asked about since.
            .devices => |found| if (is_devices) {
                if (InspectedDevices.init(act.request.user_devices.user_id, found)) |next| {
                    if (self.inspected_devices) |*old| old.deinit();
                    self.inspected_devices = next;
                } else |_| {}
            },
            .media => |m| {
                if (transfer_idx) |ti| {
                    var removed = self.transfers.orderedRemove(ti);
                    defer removed.deinit();
                    if (removed.cache_key) |k| {
                        if (self.auto_fetched.getPtr(std.hash.Wyhash.hash(0, k))) |loaded| loaded.* = true;
                        if (Playback.isForCover(k)) {
                            self.playback.makeCover(io, k, act);
                            moved_action = true;
                        } else if (!self.image_cache.put(k, m.bytes, m.content_type)) self.image_cache.putBroken(k);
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
                if (!is_silent) self.setNotice(place, .done, self.t("Download finished"));
            },
            .sent => {
                if (transfer_idx) |ti| {
                    var removed = self.transfers.orderedRemove(ti);
                    removed.deinit();
                }
                self.reader.dirty = true;
                self.media_reader.dirty = true;
                self.putNotice(place, .done, self.t("File sent"), true);
            },
            .failed => |fail| {
                if (transfer_idx) |ti| {
                    if (self.transfers.items[ti].quiet) {
                        var removed = self.transfers.orderedRemove(ti);
                        removed.deinit();
                    } else {
                        const transfer = &self.transfers.items[ti];
                        transfer.state = if (fail.kind == .canceled) .canceled else .failed;
                        transfer.failure = fail.kind;
                        if (transfer.failed_action) |*old| old.deinit();
                        if (!act.hasSecrets()) {
                            transfer.failed_action = act;
                            moved_action = true;
                        }
                    }
                }
                if (act.request == .pin_message and std.mem.eql(u8, act.request.pin_message.room_id, self.selected orelse "")) {
                    is_told = true;
                    self.message_actions.notice = if (act.request.pin_message.pinned) self.t("Could not pin the message.") else self.t("Could not unpin the message.");
                }
                if (!is_silent and !is_told) {
                    var msg_buf: [256]u8 = undefined;
                    const txt = self.locale().bufPrint(&msg_buf, "Action failed: {s}", .{self.tr(fail.kind.text())}) catch self.t("Action failed");
                    // The user canceled it, so it is no news.
                    const is_canceled = fail.kind == .canceled;
                    self.putNotice(place, if (is_canceled) .done else .failed, txt, transfer_idx != null);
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

/// Tells how a slash command went, in the room where it was typed.
fn commandDone(self: *Workspace, act: *const Inbox.Action) void {
    const place = if (self.action_places.fetchRemove(act.id)) |entry| entry.value else self.placeOf(act.request);
    const words = SlashCommands.outcome(act.request);
    // The profile page reads the new name when it is shown.
    if (act.request == .set_display_name) self.profile.asked = false;
    if (act.outcome.? != .failed) return self.setNotice(place, .done, self.tr(words.done));
    var buffer: [256]u8 = undefined;
    const kind = act.outcome.?.failed.kind;
    self.setNotice(place, .failed, self.locale().bufPrint(&buffer, "Could not {s}: {s}", .{ self.tr(words.failed), self.tr(kind.text()) }) catch self.t("The command failed"));
}

fn failNotice(self: *Workspace, place: Notice.Place, kind: Inbox.Action.Failure.Kind) void {
    var buffer: [256]u8 = undefined;
    self.setNotice(place, .failed, self.locale().bufPrint(&buffer, "Action failed: {s}", .{self.tr(kind.text())}) catch self.t("Action failed"));
}

/// A device was renamed or removed, or that failed. The server knows how it is now, also after an
/// answer that got lost.
fn deviceChanged(self: *Workspace, act: *const Inbox.Action) void {
    const outcome = act.outcome.?;
    self.own_devices.wanted = true;
    if (act.request == .rename_device) {
        if (!self.settings.devices.complete(act) and outcome == .failed) self.failNotice(.settings, outcome.failed.kind);
        return;
    }
    const is_told = self.remove_devices.complete(act);
    if (outcome == .done) {
        self.settings.devices.selected.clearRetainingCapacity();
        const count = act.request.remove_devices.device_ids.len;
        var buffer: [64]u8 = undefined;
        self.setNotice(.settings, .done, if (count == 1) self.t("Device removed") else self.locale().bufPrint(&buffer, "{d} devices removed", .{count}) catch self.t("Devices removed"));
    } else if (outcome == .failed and !is_told) self.failNotice(.settings, outcome.failed.kind);
}

fn accountChanged(self: *Workspace, act: *const Inbox.Action) void {
    const outcome = act.outcome.?;
    const is_told = self.account_security.complete(act);
    // After an answer that got lost, the server knows better too.
    if (act.request == .add_contact or act.request == .remove_contact) self.contacts.wanted = true;
    if (outcome == .done) {
        // The others may be signed out.
        if (act.request == .change_password) self.own_devices.wanted = true;
        self.setNotice(.settings, .done, switch (act.request) {
            .change_password => self.t("Password changed"),
            .add_contact => self.t("Added to your account"),
            else => self.t("Removed from your account"),
        });
    } else if (outcome == .failed and outcome.failed.kind != .canceled and !is_told) self.failNotice(.settings, outcome.failed.kind);
}

/// Reads the devices again, or marks the one that stayed as it was. True if that mark shows.
fn trustChanged(self: *Workspace, user_id: Text, device_id: Text, done: bool, place: Notice.Place) bool {
    const is_own = if (self.own_devices.list) |own| std.mem.eql(u8, own.user_id, user_id) else false;
    const inspected = (if (is_own) self.own_devices.list else self.inspected_devices) orelse return false;
    if (!std.mem.eql(u8, inspected.user_id, user_id)) return false;
    if (!done) {
        const is_open = if (place == .settings)
            is_own and self.settings.is_open and self.settings.tab == .devices
        else
            self.are_members_drawn and self.pending_select == null and std.meta.eql(place, self.roomPlace());
        for (inspected.devices) |*device| if (std.mem.eql(u8, device.device_id, device_id)) {
            device.failed = true;
            return is_open;
        };
        return false;
    }
    if (is_own) self.own_devices.keys_at = null else self.readDevices(user_id, place);
    return false;
}

fn readDevices(self: *Workspace, user_id: Text, place: Notice.Place) void {
    self.devices_action_id = self.submitFrom(place, .{ .user_devices = .{ .user_id = user_id } });
}

/// Reads the devices of the user while something shows them. What the crypto store knows can change with each sync.
fn readOwnDevices(self: *Workspace, user_id: Text) void {
    const is_shown = self.settings.is_open or self.sign_out.scope != null or self.verification.is_open or self.link_device.is_open or
        Verification.pending(self.worker.verifications.items) != null;
    self.own_devices.poll(&self.worker, user_id, is_shown, self.settings.is_open and self.settings.tab == .devices, self.settings.is_open and self.settings.tab == .account);
    self.contacts.poll(&self.worker, self.settings.is_open and self.settings.tab == .account and self.own_devices.management() == .here);
}

/// Asks before the session ends. A recovery key that is shown or on its way would be lost.
pub fn askSignOut(self: *Workspace, c: *ui.Context, scope: SignOut.Scope) void {
    if (self.setup.blocksSignOut()) return;
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.sign_out.scope = scope;
    // Keys may have come since the backup was asked about.
    self.setup.stale = true;
    c.changed = true;
}

pub fn pollWorker(self: *Workspace, io: std.Io, root: Text, session: *@import("matrix").auth.Session, store: SecretStore, remembered: bool) ?Text {
    // Both borrow the synced rooms, which a poll replaces.
    self.moderation.env = null;
    self.avatars.room = null;
    self.worker.setSubscribedRoom(self.managed_id orelse self.selected);
    const worker_changed = self.worker.poll(io, root, session, store, remembered);
    const drafts_changed = self.applyDraftAcknowledgements();
    const actions_changed = self.applyCompletedActions(io);
    if (worker_changed or drafts_changed) {
        self.reader.dirty = true;
        self.media_reader.dirty = true;
    }
    if (actions_changed) self.reader.dirty = true;
    self.settleIgnored();
    return self.worker.invalid_reason;
}

/// The rooms that were open before still show whom the user ignores since, so they are read anew.
fn settleIgnored(self: *Workspace) void {
    var hasher: std.hash.Wyhash = .init(0);
    for (self.worker.rooms.ignored) |user| {
        hasher.update(user);
        hasher.update(&.{0});
    }
    const now = hasher.final();
    if (now == self.ignored) return;
    self.ignored = now;
    self.dropPages();
}

fn dropPages(self: *Workspace) void {
    for (self.pages.items) |*p| {
        gpa.free(p.room);
        p.page.deinit();
    }
    self.pages.clearRetainingCapacity();
}

/// Another account takes the window. What is typed, open and scrolled stays for the way back.
pub fn leaveView(self: *Workspace, c: *ui.Context) void {
    self.voices.finish();
    self.playback.shrink(c);
    self.playback.stop();
    self.picture_viewer.close(c);
    self.room_menu.close(c);
    self.create_menu.close(c);
    self.list_menu.close(c);
    self.moderation.person_menu.close(c);
    self.accounts.close(c);
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.settleFocus(c);
    if (self.selected) |room| self.clearLocalTyping(room);
    c.selection.clear();
}

/// In place of `view` while another account has the window: calls, notifications and what is on its way
/// to a room go on.
pub fn background(self: *Workspace, c: *ui.Context, io: std.Io, session: *const matrix.auth.Session) void {
    const rooms = self.echoes.rooms(c.alloc(), self.worker.rooms.items, self.worker.syncs);
    self.setup.poll(&self.worker, session.user_id);
    self.settleVoice(c, rooms, self.selected);
    if (findRoom(rooms, self.selected orelse "")) |room| self.settleAttachment(c, room);
    self.settleRtc(c, io, session, null);
    self.settleCall(c, io, session.user_id, false);
    self.avatars.worker = &self.worker;
    self.avatars.load = self.customization.chat.auto_pictures;
    self.notifications.receive(&self.worker.notices, &self.settings, null);
    self.pumpNotifications(c, io);
    self.countUnread(rooms);
    if (self.worker.nextPoll()) |seconds| c.frameIn(seconds);
    if (self.worker.reconnectIn(io)) |seconds| c.frameIn(seconds);
}

pub fn pumpNotifications(self: *Workspace, c: *ui.Context, io: std.Io) void {
    self.notifications.pump(io, &self.avatars);
    if (self.notifications.isBusy()) c.frameIn(0.05);
}

/// Asks for the next frame of an account on the screen, once everything drawn has left its requests. Not in
/// `afterFrame`, as a hidden window gets no frame that is asked for there.
fn planPoll(self: *Workspace, c: *ui.Context, io: std.Io) void {
    if (self.worker.nextPoll()) |seconds| c.frameIn(seconds);
    if (self.worker.reconnectIn(io)) |seconds| c.frameIn(seconds);
    if (self.worker.media.isTransferring()) c.frameIn(progress_s);
    if (self.pending_select != null) c.frameIn(0.01);
    if (self.selected == null) return;
    const has_unread = self.reader.dirty and self.reader.job == null or
        self.showsMedia() and self.media_reader.dirty and self.media_reader.job == null;
    if (has_unread) c.frameIn(0.01);
}
/// How often a progress bar moves.
const progress_s = 0.25;

fn showsMedia(self: *const Workspace) bool {
    return self.main_view == .media_files or (self.side_panel_open or self.side_page) and self.side_panel_tab == .files;
}

fn countUnread(self: *Workspace, rooms: []const Inbox.Room) void {
    self.counts = .{};
    for (rooms) |r| self.counts.add(r.notification_count, r.highlight_count);
}

/// Whether the user is in the room or Space with this ID or alias.
pub fn knowsRoom(self: *const Workspace, id: Text) bool {
    for (self.worker.rooms.items) |room| if (isAt(room, id)) return true;
    for (self.worker.rooms.spaces) |space| if (isAt(space.room, id) or std.mem.eql(u8, space.id, id)) return true;
    return false;
}

/// Whether a dialog covers the workspace.
pub fn hasDialog(self: *const Workspace) bool {
    return self.settings.is_open or self.new_message.is_open or self.invite.room != null or self.create.is_open or self.sign_out.scope != null or self.verification.is_open or self.link_device.is_open or
        self.remove_devices.isOpen() or self.account_security.isOpen() or self.export_chat.isOpen() or self.managed_id != null or self.moderation.access != null or self.sections.isOpen() or
        self.polls.open != null or self.locations.open != null or self.report.user_id != null or self.source.is_open;
}

fn isModal(self: *const Workspace) bool {
    return self.hasDialog() or self.quick_switcher_open or self.command_palette_open;
}

/// Whether anything does that takes the keyboard and the pointer from the conversation.
fn isCovered(self: *const Workspace) bool {
    return self.isModal() or self.room_menu.id != null or self.create_menu.at != null or self.list_menu.at != null or self.more_menu.at != null or self.profile_card.at != null or self.accounts.at != null or
        self.calls.is_full or self.picture_viewer.shown != null or self.playback.expanded or self.moderation.member != null or self.moderation.person_menu.user != null;
}

/// As the shortcut does, which the menu bar of macOS takes for itself.
pub fn askSettings(self: *Workspace, c: *ui.Context) void {
    if (self.settings.is_open) self.closeSettings(c) else if (!self.hasDialog()) self.openSettings(c, null);
}

fn openSettings(self: *Workspace, c: *ui.Context, tab: ?Settings.Tab) void {
    // Their fields are gone.
    if (self.quick_switcher_open or self.command_palette_open) c.focus = 0;
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.settings.is_open = true;
    self.settings.query.set("");
    self.settings.reveal = null;
    if (tab) |next| self.settings.tab = next;
    c.changed = true;
}

fn closeSettings(self: *Workspace, c: *ui.Context) void {
    if (!self.settings.is_open) return;
    self.settings.is_open = false;
    self.settings.asks_reset = false;
    self.settings.query.set("");
    self.settleFocus(c);
    c.changed = true;
}

/// Remembers what has the keyboard, for once the dialog is gone. The first of several counts.
fn coverFocus(self: *Workspace, c: *ui.Context) void {
    if (self.dialog_focus == null) self.dialog_focus = c.focus;
    c.focus = 0;
}

/// Takes the keyboard from what a dialog covers, and gives it back once the dialog is gone.
fn settleFocus(self: *Workspace, c: *ui.Context) void {
    if (self.isModal()) {
        if (self.dialog_focus != null) return;
        self.coverFocus(c);
        // Its keys would come first.
        self.playback.volume_at = null;
    } else if (self.dialog_focus) |id| {
        self.dialog_focus = null;
        c.focus = id;
    }
}

fn openQuickSwitcher(self: *Workspace, c: *ui.Context) void {
    self.closeSettings(c);
    self.coverFocus(c);
    self.quick_switcher_open = true;
    self.overlay_query.set("");
    self.overlay_query.focus();
    c.changed = true;
}

fn openSearch(self: *Workspace, c: *ui.Context) void {
    // The field of the palette is gone once the search closes.
    if (self.command_palette_open) c.focus = self.composerField();
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.closeSettings(c);
    self.search.open(if (self.main_view == .search) self.search.restore_focus else c.focus);
    self.main_view = .search;
    c.changed = true;
}

fn closeSearch(self: *Workspace, c: *ui.Context) void {
    self.main_view = .timeline;
    c.focus = self.search.restore_focus;
    c.changed = true;
}

/// Looks in the open conversation, or in all of them where none is shown.
fn openFind(self: *Workspace, c: *ui.Context) void {
    const is_shown = self.main_view == .timeline and self.selected != null and (c.size.w >= design.space.compact_breakpoint or self.show_room);
    if (!is_shown) return self.openSearch(c);
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.closeSettings(c);
    self.find.open();
    c.changed = true;
}

/// The composer gets the keyboard, whatever had it before.
fn closeFind(self: *Workspace, c: *ui.Context) void {
    self.find.close();
    c.focus = self.composerField();
    c.changed = true;
}

fn composerField(self: *Workspace) u64 {
    if (self.message_actions.mode == .edit and self.message_actions.panel_root == null) return self.message_actions.edit_buffer.last_id;
    const draft = self.drafts.getPtr(self.selected orelse return 0) orelse return 0;
    return draft.buffer.last_id;
}

fn handleShortcuts(self: *Workspace, c: *ui.Context) void {
    // Escape gives it up.
    if (ui.dragging(c) != null) return;
    // A room where nobody can write has no button for it.
    if (c.input.shortcut != null) self.pressed = null;
    // In a call from everywhere, as nobody should have to look for it.
    if (self.isInCall() and shortcuts.Action.mute.isPressed(c)) return self.perform(c, .mute);
    if (!self.hasDialog() and self.call_view.keys(c, &self.calls)) return;
    if (self.picture_viewer.keys(c) or self.playback.keys(c)) return;
    if (self.moderation.person_menu.user != null and c.shortcut(.{ .key = ui.Shortcut.escape })) return self.moderation.person_menu.close(c);
    // The dialog takes Escape itself, and what was typed there is not lost to another shortcut.
    if (self.new_message.is_open or self.invite.room != null or self.create.is_open or self.sign_out.scope != null or self.verification.is_open or self.link_device.is_open or self.remove_devices.isOpen() or self.account_security.isOpen() or self.export_chat.isOpen() or self.managed_id != null or self.moderation.access != null or self.sections.isOpen() or
        self.polls.open != null or self.locations.open != null or self.report.user_id != null or self.source.is_open) return;
    if (self.create_menu.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) return self.create_menu.close(c);
    if (self.list_menu.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) return self.list_menu.close(c);
    if (self.profile_card.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) return self.profile_card.close(c);
    if (self.more_menu.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) return self.more_menu.close(c);
    if (self.accounts.at != null and c.shortcut(.{ .key = ui.Shortcut.escape })) return self.accounts.close(c);
    if (self.room_menu.id != null and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        _ = self.room_menu.escape(c);
        return;
    }
    MessageText.copyShortcut(c);
    if (c.shortcut(.{ .key = 'k', .cmd = true })) {
        self.command_palette_open = false;
        if (self.quick_switcher_open) self.quick_switcher_open = false else self.openQuickSwitcher(c);
    } else if (c.shortcut(.{ .key = 'p', .cmd = true, .shift = true })) {
        self.closeSettings(c);
        self.command_palette_open = !self.command_palette_open;
        self.quick_switcher_open = false;
        if (self.command_palette_open) {
            self.coverFocus(c);
            self.command_index = 0;
            self.command_query.set("");
            self.command_query.focus();
        }
    } else if (c.shortcut(.{ .key = ',', .cmd = true })) {
        if (self.settings.is_open) self.closeSettings(c) else self.openSettings(c, null);
    } else if (c.shortcut(.{ .key = 'f', .cmd = true, .shift = true })) {
        self.quick_switcher_open = false;
        self.command_palette_open = false;
        self.closeSettings(c);
        // A narrow window shows the room list by itself.
        if (c.size.w < design.space.compact_breakpoint) {
            self.main_view = .timeline;
            self.show_room = false;
        }
        self.settings.sidebars.is_list_hidden = false;
        self.query.focus();
    } else if (c.shortcut(.{ .key = 'f', .cmd = true })) {
        self.openFind(c);
    } else if (shortcuts.Action.help.isPressed(c)) {
        self.perform(c, .help);
    } else if (!self.isModal() and self.actPressed(c)) {
        return;
    } else if (!self.settings.is_open and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        if (self.quick_switcher_open) {
            self.quick_switcher_open = false;
        } else if (self.command_palette_open) {
            self.command_palette_open = false;
        } else if (self.main_view == .timeline and self.moderation.escape()) {
            c.changed = true;
        } else if (self.main_view == .timeline and (self.slash.open or !self.find.is_open) and self.slash.escape()) {
            return;
        } else if (self.main_view == .timeline and self.spelling.escape(c)) {
            return;
        } else if (self.main_view == .timeline and self.find.is_open and !self.side_page and !self.message_actions.isFloating() and !self.message_actions.mentions.open) {
            self.closeFind(c);
        } else if (self.main_view == .timeline and self.message_actions.escape(c)) {
            return;
        } else if (self.main_view == .search) {
            self.closeSearch(c);
        } else if (self.main_view == .space_overview) {
            self.leaveSpace(c);
            // Its button would show a focus ring now that a key was pressed, and look selected.
            c.focus = 0;
        } else if (self.main_view != .timeline) {
            self.main_view = .timeline;
        } else if (self.side_page) {
            self.closePage(c);
        } else if (self.side_panel_open) {
            self.side_panel_open = false;
            c.focus = 0;
        }
    }
}

fn actPressed(self: *Workspace, c: *ui.Context) bool {
    for (std.enums.values(shortcuts.Action)) |action| if (action != .mute and action.isPressed(c)) {
        self.perform(c, action);
        return true;
    };
    return false;
}

fn isInCall(self: *const Workspace) bool {
    return self.calls.call.isLive() or self.rtc != null and self.rtc.?.session.isActive();
}

/// What a combination of keys does. Those for the open room need one.
fn perform(self: *Workspace, c: *ui.Context, action: shortcuts.Action) void {
    c.changed = true;
    const is_narrow = c.size.w < design.space.compact_breakpoint;
    switch (action) {
        .room_list => if (is_narrow) {
            // It is a page of its own there.
            self.show_room = self.main_view == .timeline and !self.show_room and self.selected != null;
            self.main_view = .timeline;
        } else {
            self.settings.sidebars.is_list_hidden = !self.settings.sidebars.is_list_hidden;
        },
        .notifications => self.main_view = if (self.main_view == .notifications) .timeline else .notifications,
        .new_message => if (self.worker.ready) self.new_message.open(c, ""),
        .help => self.openSettings(c, .shortcuts),
        .mute => if (self.calls.call.isLive()) {
            self.calls.setMuted(!self.calls.call.muted);
        } else if (self.rtc) |*host| host.session.setMicrophone(!host.session.microphone),
        .side_panel, .members, .threads, .pinned, .emoji, .upload, .mark_read => {
            const room = self.selected orelse return;
            const was_shown = self.main_view == .timeline and (!is_narrow or self.show_room);
            self.main_view = .timeline;
            self.show_room = true;
            switch (action) {
                .side_panel => if (was_shown and self.sidePlace(c) != .closed) self.closeSide() else self.openSide(c, self.side_panel_tab),
                .members, .threads, .pinned => {
                    const tab: SideTab = switch (action) {
                        .members => .members,
                        .threads => .threads,
                        else => .pinned,
                    };
                    if (was_shown) self.toggleSide(c, tab) else self.openSide(c, tab);
                },
                .mark_read => {
                    // Its end is in view then, which is what counts as read.
                    if (self.room_states.getPtr(room)) |state| state.list.scrollToEnd(c);
                    self.unmark(room);
                },
                else => self.pressed = action,
            }
        },
    }
}

/// Clicks the next button, which has the key `key`, if `action` asked for it.
fn pressKey(self: *Workspace, c: *ui.Context, key: Text, action: shortcuts.Action) void {
    if (self.pressed != action) return;
    ui.key(c, key);
    const button = c.peekId(null);
    // What it opens goes beside it, so it must have a place first.
    if (c.rects.get(button) == null) return c.frameIn(0);
    self.pressed = null;
    c.a11yPress(button);
}

/// Alt+Up and Alt+Down go through the rooms of the list, with Shift only through those with something new.
fn stepRoom(self: *Workspace, c: *ui.Context, all: []const Inbox.Room, spaces: []const Inbox.Space, space: ?Inbox.Space) void {
    const Step = struct { key: u21, back: bool, unread: bool };
    const step = for ([_]Step{
        .{ .key = ui.Shortcut.up, .back = true, .unread = false },
        .{ .key = ui.Shortcut.down, .back = false, .unread = false },
        .{ .key = ui.Shortcut.up, .back = true, .unread = true },
        .{ .key = ui.Shortcut.down, .back = false, .unread = true },
    }) |step| {
        if (c.shortcut(.{ .key = step.key, .alt = true, .shift = step.unread })) break step;
    } else return;
    const subspaces = childSubSpaces(c.alloc(), spaces, space);
    const entries = self.listedEntries(c.alloc(), all, spaces, space);
    if (entries.len == 0) return;
    // Deduplicate rooms keeping each room's first eligible occurrence so symlinked rooms
    // in personal sections and sub-spaces never trap Alt+Up/Alt+Down in a cycle.
    var unique: std.ArrayList(*const Inbox.Room) = .empty;
    for (entries) |entry| {
        if (!step.unread and self.isEntryFolded(entry.owner, subspaces)) continue;
        const seen = for (unique.items) |prev| {
            if (std.mem.eql(u8, prev.id, entry.room.id)) break true;
        } else false;
        if (!seen) unique.append(c.alloc(), entry.room) catch break;
    }
    if (unique.items.len == 0) return;
    const maybe_current = for (unique.items, 0..) |room, i| {
        if (std.mem.eql(u8, self.selected orelse "", room.id)) break i;
    } else null;
    if (maybe_current) |current| {
        for (1..unique.items.len + 1) |n| {
            const room = unique.items[(current + if (step.back) unique.items.len - n else n) % unique.items.len];
            if (std.mem.eql(u8, self.selected orelse "", room.id)) continue;
            if (step.unread and !room.isUnread()) continue;
            self.queueSelect(room.id);
            self.show_room = true;
            self.main_view = .timeline;
            return;
        }
        return;
    }
    // The open room is either folded or outside the list: step from its raw position if present.
    const raw_current = for (entries, 0..) |entry, i| {
        if (std.mem.eql(u8, self.selected orelse "", entry.room.id)) break i;
    } else if (step.back) 0 else entries.len - 1;
    for (1..entries.len + 1) |n| {
        const entry = entries[(raw_current + if (step.back) entries.len - n else n) % entries.len];
        const room = entry.room;
        if (std.mem.eql(u8, self.selected orelse "", room.id)) continue;
        if (step.unread and !room.isUnread()) continue;
        if (!step.unread and self.isEntryFolded(entry.owner, subspaces)) continue;
        self.queueSelect(room.id);
        self.show_room = true;
        self.main_view = .timeline;
        return;
    }
}

/// What a drag in the room list carries: the hash of the ID of a room, or a kind of section and a 1.
const Dragged = union(enum) {
    room: Inbox.Room,
    section: Sections.Kind,

    fn payloadOf(id: Text) u64 {
        return std.hash.Wyhash.hash(0, id) & ~@as(u64, 1);
    }

    fn payload(kind: Sections.Kind) u64 {
        return @as(u64, @backingInt(kind)) << 1 | 1;
    }

    fn of(value: u64, rooms: []const Inbox.Room) ?Dragged {
        if (value & 1 == 1) return .{ .section = std.enums.fromInt(Sections.Kind, value >> 1) orelse return null };
        for (rooms) |room| if (payloadOf(room.id) == value) return .{ .room = room };
        return null;
    }

    /// Whether letting go over the section would change anything.
    fn fits(self: Dragged, section: Section) bool {
        switch (self) {
            .section => |kind| return kind != section.kind and section.kind != .low_priority,
            .room => |room| {
                if (section.eql(.of(room))) return false;
                // Whether it is a chat with a person is not a matter of its place.
                return switch (section.kind) {
                    .direct, .rooms => section.eql(.natural(room)),
                    .favourites, .custom, .low_priority => true,
                };
            },
        }
    }
};

const list_gap = 2;
const heading_height = 30;

/// The height of what the list has so far, with the gap after it. Null if some of it is new.
fn heightAbove(c: *ui.Context, list: ui.Div) ?f32 {
    const box = c.node(list.index);
    var height = box.style.padding.top;
    var child = box.first_child;
    while (child != std.math.maxInt(u32)) : (child = c.node(child).next) height += (c.rects.get(c.node(child).id) orelse return null).h + list_gap;
    return height;
}

/// The rooms whose rows have to be there while they are out of view: the one with the keyboard, the one
/// with the open menu, and the dragged one.
fn keptRows(self: *const Workspace, c: *ui.Context, shown: []const *const Inbox.Room) []const usize {
    const hashes = [_]u64{
        self.list_focus,
        if (self.room_menu.id) |id| Dragged.payloadOf(id) else 0,
        if (ui.dragging(c)) |drag| drag.payload else 0,
    };
    var kept: std.ArrayList(usize) = .empty;
    if (std.mem.allEqual(u64, &hashes, 0)) return &.{};
    for (shown, 0..) |room, index| if (std.mem.findScalar(u64, &hashes, Dragged.payloadOf(room.id)) != null) kept.append(c.alloc(), index) catch break;
    return kept.items;
}

/// A section as the list has it now.
const Part = struct {
    section: Section,
    /// When set, this part is a joined child sub-space category under the open Space.
    subspace: ?Inbox.Space = null,
    rooms: []const *const Inbox.Room,
    /// Of the rows that show.
    heights: []const f32,
    /// In place of rows.
    hint: ?Text,
    /// From the top of what the list holds.
    y: f32,
    /// It would take what is dragged.
    fits: bool,
    /// It is there for the drag only.
    is_passing: bool,

    const hint_height = 26;

    fn height(self: Part) f32 {
        return heading_height + LongList.heightOf(self.heights, list_gap) + @as(f32, if (self.hint != null) hint_height + list_gap else 0);
    }
};

/// How far the list can scroll with sections that end at `y`, with the gap after them.
fn listEnd(c: *ui.Context, list: ui.Div, y: f32) f32 {
    const rect = c.rects.get(list.id()) orelse return 0;
    return @max(0, y - list_gap + c.node(list.index).style.padding.bottom - rect.h);
}

/// Keeps the rows where they are when a drag brings and takes sections, and goes on at the edges.
fn scrollForDrag(self: *Workspace, c: *ui.Context, list: ui.Div, parts: []const Part, y: f32, active: ?ui.DragActive, is_dragging: bool) void {
    const before = c.scroll.get(list.id()) orelse 0;
    var offset = before;
    if (is_dragging and self.drag_shift == null) {
        var shift: f32 = 0;
        for (parts) |part| if (part.is_passing and part.y < offset + shift) {
            shift += part.height() + list_gap;
        };
        self.drag_shift = shift;
        offset += shift;
    } else if (!is_dragging) if (self.drag_shift) |shift| {
        self.drag_shift = null;
        offset -= shift;
    };
    if (active) |drag| if (c.rects.get(list.id())) |rect| if (rect.contains(drag.point)) {
        const edge = 28;
        const speed: f32 = if (drag.point.y < rect.y + edge) -360 else if (drag.point.y > rect.y + rect.h - edge) 360 else 0;
        const end = listEnd(c, list, y);
        const next = std.math.clamp(offset + speed * @min(c.dt, 0.1), 0, end);
        if (speed != 0 and next != offset) {
            offset = next;
            c.frameIn(0);
        }
    };
    if (offset != before) ui.setScrollOffset(c, list.id(), .y, @max(0, offset));
}

/// Every part of the room list that is there now, in order, each with its rooms.
fn viewSections(self: *Workspace, c: *ui.Context, sys: design.System, list: ui.Div, rooms: []const Inbox.Room, spaces: []const Inbox.Space, entries: []const ListedEntry, space: ?Inbox.Space, is_live: bool) void {
    const tk = sys.tokens;
    const can_drag = is_live and self.worker.ready;
    const active = if (can_drag) ui.dragging(c) else null;
    if (!c.payload_drag.dragging and c.payload_drag.source == 0) self.clearDragOrigin();
    // Also in the frame that lets it go, as the sections have to be there to take it.
    const dragged: ?Dragged = if (can_drag and c.payload_drag.dragging) .of(c.payload_drag.payload, rooms) else null;
    const list_rect = c.rects.get(list.id()) orelse ui.Rect{};
    const is_whole = is_live and !self.isFiltered();
    const subspaces = childSubSpaces(c.alloc(), spaces, space);
    const tags = Sections.customTags(c.alloc(), rooms, &self.settings.sections, self.ownSections(c.alloc())) catch &.{};
    const shown = c.alloc().alloc(*const Inbox.Room, entries.len) catch return;
    for (shown, entries) |*dst, entry| dst.* = entry.room;
    var parts: std.ArrayList(Part) = .empty;
    const heights = c.alloc().alloc(f32, shown.len) catch return;
    const sizes: design.RoomRowSizes = .of(c, sys, self.settings.compact_sidebar);
    for (heights, shown) |*height, room| {
        const row = self.roomRow(c, sys, room.*, is_live);
        const thread_count = self.threadsUnder(room.id).len;
        const threads_h: f32 = if (thread_count > 0) list_gap + @as(f32, @floatFromInt(thread_count)) * thread_row_height else 0;
        height.* = sizes.height(row) + 2 * self.rowPadding(row) + threads_h;
        if (self.voiceSession(room.*)) |session| {
            var lines: usize = 2;
            for (session.participants.items) |peer| {
                if (peer.user_id != null) lines += 1;
            }
            height.* += list_gap + voice_line * @as(f32, @floatFromInt(lines));
        }
    }
    const above = heightAbove(c, list);
    var y = above orelse 0;
    var next: usize = 0;
    for (self.settings.sections.all()) |kind| {
        for (if (kind == .custom) tags else &[_]Text{""}) |tag| {
            const section: Section = .{ .kind = kind, .tag = tag };
            const owner: ListOwner = .{ .section = section };
            const first = next;
            while (next < entries.len and entries[next].owner.eql(owner)) next += 1;
            const is_space_row = if (self.drag_origin) |origin| origin != .section else false;
            const move_to_root = kind == .rooms and space != null and space.?.can_add and subspaces.len > 0 and
                self.dragOriginSubSpace() != null and
                if (dragged) |what| what == .room and !Sections.isDirect(what.room) and !space.?.lists(what.room.id) else false;
            // Dropping a Space/sub-space row onto Rooms is a Space move, not a personal-tag removal.
            const fits = move_to_root or if (kind == .rooms and is_space_row) false else if (dragged) |what| what.fits(section) else false;
            const is_empty = next == first;
            // Private sections (Favourites, custom, Low priority) stay hidden when empty,
            // appearing only as drop targets while dragging a room.
            const stays = switch (kind) {
                .rooms => is_whole and subspaces.len == 0,
                .direct => is_whole and space == null,
                .favourites, .custom, .low_priority => false,
            };
            if (is_empty and !stays and !(fits and dragged.? == .room)) continue;
            const is_folded = self.isFolded(section);
            parts.append(c.alloc(), .{
                .section = section,
                .rooms = shown[first..next],
                .heights = if (is_folded) &.{} else heights[first..next],
                .hint = if (!is_empty or is_folded) null else switch (kind) {
                    .custom, .favourites, .low_priority => if (can_drag) sys.t("No rooms yet. Drag one here.") else sys.t("No rooms yet"),
                    .direct => if (shown.len > 0) sys.t("No direct messages yet") else null,
                    .rooms => if (shown.len > 0) sys.t("No rooms yet") else null,
                },
                .y = y,
                .fits = fits,
                .is_passing = is_empty and !stays,
            }) catch return;
            y += parts.items[parts.items.len - 1].height() + list_gap;
        }
        if (kind == .rooms and space != null and subspaces.len > 0) {
            for (subspaces, 0..) |sub, sub_idx| {
                const owner: ListOwner = .{ .subspace = sub_idx };
                const sub_first = next;
                while (next < entries.len and entries[next].owner.eql(owner)) next += 1;
                const sub_empty = next == sub_first;
                const sub_fits = if (dragged) |what| what == .room and sub.can_add and !sub.lists(what.room.id) and !Sections.isDirect(what.room) else false;
                if (sub_empty and !is_whole and !sub_fits) continue;
                const sub_folded = self.isFoldedSubSpace(sub.id);
                parts.append(c.alloc(), .{
                    .section = .{ .kind = .rooms },
                    .subspace = sub,
                    .rooms = shown[sub_first..next],
                    .heights = if (sub_folded) &.{} else heights[sub_first..next],
                    .hint = if (!sub_empty or sub_folded) null else sys.t("No rooms yet"),
                    .y = y,
                    .fits = sub_fits,
                    .is_passing = sub_empty and !is_whole,
                }) catch return;
                y += parts.items[parts.items.len - 1].height() + list_gap;
            }
        }
    }
    self.scrollForDrag(c, list, parts.items, y, if (dragged != null) active else null, dragged != null);
    const scrolled = c.scroll.get(list.id()) orelse 0;
    // Layout keeps the offset within the list, which can be shorter than in the last frame.
    const from = if (above == null) 0 else @min(scrolled, @max(0, y - c.size.h));
    const offset = @min(scrolled, listEnd(c, list, y));
    const keep = self.keptRows(c, shown);
    var target: ?Part = null;
    var first: usize = 0;
    for (parts.items) |part| {
        const section = part.section;
        if (part.subspace) |sub| ui.key(c, c.print("subspace-box:{s}", .{sub.id})) else ui.key(c, c.print("section-box:{t}:{s}", .{ section.kind, section.tag }));
        const box = ui.div(c).column().wFull().gap(list_gap);
        defer box.end();
        if (part.fits and list_rect.contains(c.input.mouse)) {
            const top = list_rect.y + part.y - offset;
            // Up to the next one, so that no place between them takes nothing.
            if (c.input.mouse.y >= top and c.input.mouse.y < top + part.height() + list_gap) target = part;
        }
        if (part.subspace) |sub| self.viewSubSpaceSection(c, sys, sub, part.rooms, is_live) else self.viewSection(c, sys, section, part.rooms, is_live);
        if (part.hint) |hint| {
            const line = ui.div(c).row().wFull().h(Part.hint_height).px(20).itemsCenter();
            ui.text(c, hint, .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
            line.end();
        }
        const rows_top = part.y + heading_height + list_gap;
        var rows: LongList = .{
            .heights = part.heights,
            .gap = list_gap,
            // An unknown height above the rows leaves none out.
            .from = if (above == null) 0 else from - rows_top,
            .to = if (above == null) std.math.inf(f32) else from + c.size.h - rows_top,
            .keep = keep,
            .first = first,
        };
        while (rows.next(c)) |index| {
            const room = part.rooms[index];
            const row_origin: RowOrigin = if (part.subspace) |sub| .{ .subspace = sub.id } else if (part.section.kind == .rooms and space != null) .{ .parent_space = space.?.id } else .{ .section = part.section.kind };
            self.viewRoomRow(c, sys, room.*, row_origin, is_live);
            if (self.voiceSession(room.*)) |session| self.voiceRoster(c, sys, room, session);
            const threads = self.threadsUnder(room.id);
            if (threads.len > 0) {
                // Zero gap inside the thread group keeps the vertical tree stem continuous.
                ui.key(c, c.print("threads-of:{s}", .{room.id}));
                const group = ui.div(c).column().wFull();
                defer group.end();
                for (threads, 0..) |thread, ti| self.viewThreadRow(c, sys, room.id, thread, ti + 1 == threads.len);
            }
        }
        first += part.rooms.len;
    }
    if (target) |part| {
        if (ui.dropTarget(c, list_rect) != null) {
            switch (dragged.?) {
                .section => |kind| self.settings.sections.place(kind, part.section.kind),
                .room => |room| if (part.subspace) |target_sub| {
                    const source = self.sourceSpaceForMove(space, subspaces, room.id, target_sub.id);
                    self.moveRoomSpace(c, room.id, source, target_sub.id);
                } else if (part.section.kind == .rooms and space != null and space.?.can_add and subspaces.len > 0 and !space.?.lists(room.id) and !Sections.isDirect(room) and self.dragOriginSubSpace() != null) {
                    const source = self.sourceSpaceForMove(space, subspaces, room.id, space.?.id);
                    self.moveRoomSpace(c, room.id, source, space.?.id);
                } else if (!(part.section.kind == .rooms and (if (self.drag_origin) |origin| origin != .section else false))) {
                    self.moveTo(c, room, part.section);
                },
            }
            c.changed = true;
        }
        // Over the rows, which are opaque, and no further than the list.
        const x = list_rect.x + 6;
        const w = list_rect.w - 12;
        const end = list_rect.y + list_rect.h;
        ui.key(c, "drop-place");
        switch (dragged.?) {
            .room => {
                const top = @max(list_rect.y, list_rect.y + part.y - offset);
                const bottom = @min(end, list_rect.y + part.y - offset + part.height());
                ui.div(c).fixed().offset(x, top).w(w).h(@max(0, bottom - top)).layer(1).rounded(sys.radius).bg(sys.theme.accent.alpha(0.14)).border(sys.theme.accent).borderW(1).end();
            },
            // All of the user's own sections move as one.
            .section => |kind| {
                const goes_up = self.settings.sections.isBefore(part.section, .{ .kind = kind });
                var edge = part.y;
                for (parts.items) |other| if (other.section.kind == part.section.kind) {
                    edge = if (goes_up) @min(edge, other.y - list_gap) else @max(edge, other.y + other.height());
                };
                ui.div(c).fixed().offset(x, std.math.clamp(list_rect.y + edge - offset, list_rect.y, @max(list_rect.y, end - 2))).w(w).h(2).layer(1).bg(sys.theme.accent).end();
            },
        }
    }
    const what = dragged orelse return;
    const at = (active orelse return).point;
    ui.key(c, "list-drag");
    const ghost = ui.div(c).fixed().offset(at.x + 12, at.y + 8).layer(20).row().h(28).maxW(220).px(10).gap(6).itemsCenter().rounded(sys.radius).bg(tk.surface_highest).border(sys.theme.accent).borderW(1).shadowLg();
    defer ghost.end();
    design.icon(c, if (what == .room) .forum else .folder, 13, tk.on_surface_variant);
    ui.text(c, switch (what) {
        .room => |room| design.clip(room.title),
        .section => |kind| sys.tr(kind.label()),
    }, .{ .size = sys.size(.label), .weight = .medium, .truncate = .ellipsis });
}

const thread_row_height = 26;

/// The threads that the list shows below the row of a room, which are those of the open one.
fn threadsUnder(self: *const Workspace, room_id: Text) []const ThreadView.Recent.Item {
    return if (std.mem.eql(u8, self.selected orelse return &.{}, room_id)) self.threads.recent.of(room_id) else &.{};
}

fn viewThreadRow(self: *Workspace, c: *ui.Context, sys: design.System, room_id: Text, thread: ThreadView.Recent.Item, is_last: bool) void {
    const tk = sys.tokens;
    const is_open = self.main_view == .timeline and self.showsSide(c, .threads) and std.mem.eql(u8, self.active_thread_root orelse "", thread.root_id);
    ui.key(c, c.print("thread-row:{s}", .{thread.root_id}));
    const line = ui.div(c).row().wFull().h(thread_row_height).itemsCenter();
    defer line.end();
    // Below the middle of the picture of the room. `├` while another thread follows, `└` on the last one.
    ui.div(c).w(if (self.settings.compact_sidebar) 19 else 23).h(1).end();
    {
        const branch = ui.div(c).w(9).hFull().column();
        defer branch.end();
        const upper = ui.div(c).row().wFull().h(thread_row_height / 2).itemsEnd();
        ui.div(c).w(1).hFull().bg(tk.outline).end();
        ui.div(c).w(8).h(1).bg(tk.outline).end();
        upper.end();
        if (!is_last) ui.div(c).w(1).grow().bg(tk.outline).end();
    }
    const row = ui.div(c).row().w(0).grow().minW(0).h(thread_row_height - 2).px(8).gap(6).itemsCenter().rounded(sys.radius).control();
    if (is_open) _ = row.bg(tk.surface_high);
    if (ui.dragging(c) == null) _ = row.hover(tk.surface_high);
    {
        const name = ui.div(c).row().w(0).grow().minW(0);
        defer name.end();
        const has_news = thread.unread > 0;
        ui.text(c, thread.title, .{ .size = sys.size(.label), .weight = if (has_news or is_open) .semibold else .regular, .color = if (has_news or is_open) sys.theme.text else tk.on_surface_variant, .truncate = .ellipsis });
    }
    design.countBadge(c, sys, thread.unread, 0);
    row.end();
    ui.access.describe(c, row.index, .{ .role = .button, .label = sys.fmt(c, "Thread {s}", .{thread.title}) });
    if (LongList.hasFocus(c, line.index)) self.list_focus = Dragged.payloadOf(room_id);
    if (ContextMenu.asked(c, row)) |at| self.openRoomMenu(c, room_id, at);
    if (!c.interact(row.index, .{ .focusable = true }).clicked) return;
    self.show_room = true;
    self.main_view = .timeline;
    self.openThread(c, thread.root_id);
}

const voice_line = 30;

fn voiceSession(self: *Workspace, room: Inbox.Room) ?*Rtc.RtcSession {
    if (!room.is_call) return null;
    const session = &(self.rtc orelse return null).session;
    return if (session.isIn(room.id) and session.isActive()) session else null;
}

fn voiceRoster(self: *Workspace, c: *ui.Context, sys: design.System, room: *const Inbox.Room, session: *Rtc.RtcSession) void {
    const id = room.id;
    ui.key(c, c.print("voice:{s}", .{id}));
    const group = ui.div(c).column().wFull().pl(if (self.settings.compact_sidebar) 28 else 32).pr(6);
    defer group.end();
    const now = wallMs(session.io);
    const speaker = self.rtc.?.grid.activeSpeaker(c, session, now);
    ui.key(c, "local");
    self.voicePerson(c, sys, room, session.user_id, !session.microphone, false, false, if (self.rtc_connected_at) |start| now -| start else null);
    for (session.participants.items) |peer| {
        const user = peer.user_id orelse continue;
        ui.key(c, peer.identity);
        const local_muted = session.isPeerMuted(user);
        self.voicePerson(c, sys, room, user, peer.tracks.get(.microphone) == null, local_muted, !local_muted and speaker != null and speaker.? == std.hash.Wyhash.hash(0, peer.identity), null);
    }
    ui.key(c, "invite");
    const invite = ui.div(c).row().wFull().px(4).h(voice_line).itemsCenter().gap(8).rounded(sys.radius_sm).hover(sys.tokens.surface_high).control();
    defer invite.end();
    if (LongList.hasFocus(c, invite.index)) self.list_focus = Dragged.payloadOf(id);
    const label = sys.t("Invite to voice");
    ui.access.describe(c, invite.index, .{ .role = .button, .label = label });
    design.icon(c, .user_plus, 18, sys.tokens.on_surface_variant);
    ui.text(c, label, .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    if (c.interact(invite.index, .{ .focusable = true }).clicked) self.invite.open(c, id);
}

const PersonAction = enum { profile, kick, ban, mention };

const RowOrigin = union(enum) {
    section: Sections.Kind,
    parent_space: Text,
    subspace: Text,
};

const DragOrigin = union(enum) {
    section: Sections.Kind,
    parent_space: []u8,
    subspace: []u8,

    fn deinit(self: DragOrigin) void {
        switch (self) {
            .section => {},
            .parent_space, .subspace => |id| gpa.free(id),
        }
    }
};

const PendingUnlink = struct {
    space_id: []u8,
    room_id: []u8,
    place: Notice.Place,

    fn deinit(self: PendingUnlink) void {
        gpa.free(self.space_id);
        gpa.free(self.room_id);
    }
};

fn clearDragOrigin(self: *Workspace) void {
    if (self.drag_origin) |origin| origin.deinit();
    self.drag_origin = null;
}

fn setDragOrigin(self: *Workspace, origin: RowOrigin) void {
    const next: DragOrigin = switch (origin) {
        .section => |kind| .{ .section = kind },
        .parent_space => |id| .{ .parent_space = gpa.dupe(u8, id) catch return },
        .subspace => |id| .{ .subspace = gpa.dupe(u8, id) catch return },
    };
    self.clearDragOrigin();
    self.drag_origin = next;
}

fn dragOriginSubSpace(self: *const Workspace) ?Text {
    return switch (self.drag_origin orelse return null) {
        .subspace => |id| id,
        else => null,
    };
}

/// Returns the writable source Space ID to unlink after moving `room_id` into `target_id`,
/// preserving unrelated Space memberships.
fn sourceSpaceForMove(self: *const Workspace, parent: ?Inbox.Space, subspaces: []const Inbox.Space, room_id: Text, target_id: Text) ?Text {
    const origin = self.drag_origin orelse return null;
    const src_id: Text = switch (origin) {
        .section => return null,
        .parent_space => |id| id,
        .subspace => |id| id,
    };
    if (std.mem.eql(u8, src_id, target_id)) return null;
    if (parent) |p| if (std.mem.eql(u8, p.id, src_id)) {
        return if (p.can_add and p.lists(room_id)) p.id else null;
    };
    for (subspaces) |sub| if (std.mem.eql(u8, sub.id, src_id)) {
        return if (sub.can_add and sub.lists(room_id)) sub.id else null;
    };
    return null;
}

fn openPersonInRoom(self: *Workspace, c: *ui.Context, room_id: Text, user_id: Text, action: PersonAction) void {
    if (std.mem.eql(u8, self.selected orelse "", room_id)) {
        switch (action) {
            .profile => self.moderation.open(c, user_id),
            .kick => {
                self.moderation.open(c, user_id);
                self.moderation.confirm = .kick;
            },
            .ban => {
                self.moderation.open(c, user_id);
                self.moderation.confirm = .ban;
            },
            .mention => {
                self.show_room = true;
                self.main_view = .timeline;
                if (self.findPlace(room_id)) |place| if (place.room.is_call) self.showCall(false);
                self.message_actions.setInsert(.room, c.print("{s} ", .{user_id}));
            },
        }
        return;
    }
    const room_copy = gpa.dupe(u8, room_id) catch return;
    const user_copy = gpa.dupe(u8, user_id) catch {
        gpa.free(room_copy);
        return;
    };
    if (self.pending_person) |old| {
        gpa.free(old.room);
        gpa.free(old.user);
    }
    self.pending_person = .{ .room = room_copy, .user = user_copy, .action = action };
    self.goToRoom(room_id);
}

fn voicePerson(self: *Workspace, c: *ui.Context, sys: design.System, room: *const Inbox.Room, user: Text, muted: bool, local_muted: bool, speaking: bool, elapsed: ?u64) void {
    const row = ui.div(c).row().wFull().px(4).h(voice_line).itemsCenter().gap(8).rounded(sys.radius_sm).hover(sys.tokens.surface_high).control();
    defer row.end();
    if (LongList.hasFocus(c, row.index)) self.list_focus = Dragged.payloadOf(room.id);
    const name = design.personName(c, room.members, user);
    ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}{s}{s}{s}", .{ name, if (muted) sys.t(", muted") else "", if (local_muted) sys.t(", muted for you") else "", if (speaking) sys.t(", speaking") else "" }) });
    {
        const face = ui.div(c).size(22, 22).rounded(11).bg(sys.tokens.surface_high).center().clip();
        defer face.end();
        ui.access.hide(c, face.index);
        if (!self.avatars.picture(c, face, room.avatars.get(user), 22, 11)) ui.text(c, initial(name), .{ .size = 11, .weight = .bold });
    }
    ui.text(c, name, .{ .size = sys.size(.label), .weight = .semibold, .color = if (speaking) design.toneColors(sys, .success).fg else if (local_muted) sys.tokens.on_surface_variant else sys.theme.text, .truncate = .ellipsis });
    if (muted or local_muted) Rtc.RtcRoomBadge.icon(c, .microphone_off, 14, if (local_muted) design.toneColors(sys, .warning).fg else sys.tokens.on_surface_variant);
    if (elapsed) |ms| {
        ui.spacer(c);
        var buffer: [16]u8 = undefined;
        ui.text(c, c.print("{s}", .{@import("client/CallHistory.zig").duration(&buffer, ms)}), .{ .size = sys.size(.caption), .color = design.toneColors(sys, .success).fg });
        c.frameIn(1);
    }
    if (ContextMenu.asked(c, row)) |at| {
        self.moderation.person_menu.openInRoom(c, user, room.id, at);
        c.changed = true;
    }
    if (c.interact(row.index, .{ .focusable = true }).clicked) {
        self.openPersonInRoom(c, room.id, user, .profile);
        c.changed = true;
    }
}

/// Cancels any queued deferred unlink of `(space_id, room_id)` so a newer move back into
/// `space_id` cannot be undone when an earlier move finishes.
fn cancelPendingUnlinks(self: *Workspace, space_id: Text, room_id: Text) void {
    var stale: [8]u64 = undefined;
    var count: usize = 0;
    var iter = self.pending_unlinks.iterator();
    while (iter.next()) |entry| {
        if (!std.mem.eql(u8, entry.value_ptr.space_id, space_id) or !std.mem.eql(u8, entry.value_ptr.room_id, room_id)) continue;
        if (count < stale.len) {
            stale[count] = entry.key_ptr.*;
            count += 1;
        }
    }
    for (stale[0..count]) |old_id| {
        if (self.pending_unlinks.fetchRemove(old_id)) |removed| {
            self.echoes.dropChild(old_id, removed.value.space_id, removed.value.room_id, false);
            removed.value.deinit();
        }
    }
}

/// Links `room_id` into `target_space` with immediate optimistic UI and, only after that link
/// succeeds, unlinks it from `source_space`.
fn moveRoomSpace(self: *Workspace, c: *const ui.Context, room_id: Text, source_space: ?Text, target_space: Text) void {
    const place = self.herePlace(c);
    const link_id = self.submitFrom(place, .{ .link_child = .{ .space_id = target_space, .room_id = room_id, .linked = true } }) orelse {
        return self.setNotice(place, .failed, self.t("Could not change the Space."));
    };
    self.cancelPendingUnlinks(target_space, room_id);
    self.echoes.setLink(target_space, room_id, true, link_id);
    const from = source_space orelse return;
    const space_copy = gpa.dupe(u8, from) catch return;
    const room_copy = gpa.dupe(u8, room_id) catch {
        gpa.free(space_copy);
        return;
    };
    self.pending_unlinks.put(gpa, link_id, .{ .space_id = space_copy, .room_id = room_copy, .place = place }) catch {
        gpa.free(space_copy);
        gpa.free(room_copy);
        return;
    };
    self.echoes.setLink(from, room_id, false, link_id);
}

/// A row of one line needs less around it than one of two.
fn rowPadding(self: *const Workspace, row: design.RoomRow) f32 {
    if (self.settings.compact_sidebar) return 4;
    const padding = self.customization.density.rowPadY();
    return if (row.subtitle == null) padding - 2 else padding;
}

/// What the row of the room shows, but for what does not change its height.
fn roomRow(self: *const Workspace, c: *ui.Context, sys: design.System, room: Inbox.Room, is_live: bool) design.RoomRow {
    const current = std.mem.eql(u8, self.selected orelse "", room.id);
    const draft_sub: ?Text = if (!current) blk: {
        const d = self.drafts.get(room.id) orelse break :blk null;
        const txt = std.mem.trim(u8, d.buffer.text(), " \t\r\n");
        break :blk if (txt.len > 0) sys.fmt(c, "[Draft] {s}", .{design.clip(txt)}) else null;
    } else null;
    return .{
        .initial = initial(room.title),
        .avatars = null,
        .url = room.avatar_url,
        .title = room.title,
        .subtitle = draft_sub orelse if (!is_live) sampleSubtitle(room.id) else null,
        .timestamp = if (!is_live) sampleTimestamp(room.id) else null,
        .unread = room.notification_count,
        .highlight = room.highlight_count,
        .encrypted = room.encrypted,
        .selected = current,
        .marked = room.marked_unread,
        .call = self.callSummary(room),
        .compact = self.settings.compact_sidebar,
    };
}

/// A room of the list. What can be done with it shows under the pointer, for the keyboard and on the
/// open one.
fn viewRoomRow(self: *Workspace, c: *ui.Context, sys: design.System, room: Inbox.Room, origin: RowOrigin, is_live: bool) void {
    const tk = sys.tokens;
    const current = std.mem.eql(u8, self.selected orelse "", room.id);
    const can_change = is_live and self.worker.ready;
    ui.key(c, room.id);
    // Another page beside the list, like the notifications, is not this room.
    const is_open = current and switch (self.main_view) {
        .timeline, .search, .media_files => true,
        .home, .notifications, .space_overview, .invite => false,
    };
    const row = ui.div(c).row().wFull().itemsCenter().rounded(sys.radius).clip().bg(if (is_open) tk.surface_high else if (current) tk.surface else tk.surface_low);
    // While something is dragged, only its place lights up.
    if (ui.dragging(c) == null) _ = row.hover(tk.surface_high);
    if (is_open) design.selectedMark(c, sys);
    defer {
        row.end();
        if (LongList.hasFocus(c, row.index)) self.list_focus = Dragged.payloadOf(room.id);
        if (is_live) if (ContextMenu.asked(c, row)) |at| self.openRoomMenu(c, room.id, at);
    }
    const is_hovered = c.interact(row.index, .{}).hovered;
    const has_menu = self.room_menu.id != null and std.mem.eql(u8, self.room_menu.id.?, room.id);
    const has_focus = c.focus_indicated and if (c.rects.get(c.focus)) |f| if (c.rects.get(row.id())) |r| r.contains(.{ .x = f.x + f.w / 2, .y = f.y + f.h / 2 }) else false else false;
    const has_actions = can_change and ui.dragging(c) == null and (is_hovered or current or has_menu or has_focus);
    {
        ui.key(c, "row-main");
        var look = self.roomRow(c, sys, room, is_live);
        const main = ui.div(c).grow().minW(0).px(8).py(self.rowPadding(look)).control();
        const presence = if (Presence.partner(room)) |other| self.worker.presenceOf(other) else null;
        look.avatars = &self.avatars;
        look.muted = room.notify_mode == .mute and !has_actions;
        look.presence = if (presence) |entry| entry.presence else null;
        design.roomRow(c, sys, look);
        main.end();
        design.describeRoom(c, sys, main, room.encrypted, room.marked_unread, current, if (presence) |entry| sys.tr(Presence.label(entry)) else null, room.is_call);
        const it = if (can_change) blk: {
            const drag = ui.dragSourceWith(c, main.index, Dragged.payloadOf(room.id), .{ .focusable = true });
            if (c.payload_drag.source == drag.interaction.id) self.setDragOrigin(origin);
            break :blk drag.interaction;
        } else c.interact(main.index, .{ .focusable = true });
        if (it.clicked) {
            if (!current) self.queueSelect(room.id) else self.opened(room.id);
            self.show_room = true;
            self.main_view = .timeline;
            c.frameIn(0);
            c.changed = true;
        }
    }
    if (!has_actions) return;
    const actions = ui.div(c).row().pr(6).gap(2).itemsCenter();
    defer actions.end();
    if (room.notify_mode) |mode| if (design.rowButton(c, "bell", if (mode == .mute) .bell_off else .bell, sys, sys.fmt(c, "Notifications of {s}", .{design.clip(room.title)}))) self.room_menu.openNotify(c, room.id);
    if (design.rowButton(c, "more", .more, sys, sys.fmt(c, "More about {s}", .{design.clip(room.title)}))) self.openRoomMenu(c, room.id, null);
}

/// The heading of a part of the room list, which folds it, with how to start something new in it.
fn viewSection(self: *Workspace, c: *ui.Context, sys: design.System, section: Section, rooms: []const *const Inbox.Room, is_live: bool) void {
    const tk = sys.tokens;
    const is_folded = self.isFolded(section);
    ui.key(c, c.print("section:{t}:{s}", .{ section.kind, section.tag }));
    const row = ui.div(c).row().wFull().h(heading_height).itemsCenter().gap(6);
    defer {
        row.end();
        if (is_live) if (ContextMenu.asked(c, row)) |at| self.list_menu.openAt(c, sectionOwner(c, section), at);
    }
    {
        const heading = ui.div(c).row().grow().minW(0).h(24).px(4).itemsCenter().gap(4).rounded(sys.radius).control();
        if (ui.dragging(c) == null) _ = heading.hover(tk.surface_high);
        defer heading.end();
        ui.access.describe(c, heading.index, .{ .role = .button, .label = c.print("{s} {s}, {d}", .{ if (is_folded) sys.t("Show") else sys.t("Fold"), section.title(sys, self.ownSections(c.alloc())), rooms.len }) });
        design.icon(c, if (is_folded) .chevron_right else .chevron_down, 12, tk.on_surface_variant);
        ui.text(c, section.title(sys, self.ownSections(c.alloc())), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.text(c, c.print("{d}", .{rooms.len}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        if (is_folded) {
            var unread: u64 = 0;
            var mentions: u64 = 0;
            var marked = false;
            for (rooms) |room| {
                marked = marked or room.marked_unread;
                unread += room.notification_count;
                mentions += room.highlight_count;
            }
            if (mentions > 0) design.badge(c, sys, c.print("@{d}", .{mentions}), tk.mention, tk.on_mention, null) else if (unread > 0) design.badge(c, sys, sys.fmt(c, "{d} new", .{unread}), tk.surface_highest, sys.theme.text, null) else if (marked) design.unreadDot(c, sys);
        }
        // Low priority is always last.
        const it = if (is_live and self.worker.ready and section.kind != .low_priority) ui.dragSourceWith(c, heading.index, Dragged.payload(section.kind), .{ .focusable = true }).interaction else c.interact(heading.index, .{ .focusable = true });
        if (it.clicked) {
            // A filter shows what is folded, so nothing would happen now.
            if (!self.isFiltered()) self.settings.sections.toggle(section);
            c.changed = true;
        }
    }
    // The preview has no server.
    if (!is_live) return;
    switch (section.kind) {
        .favourites, .low_priority => {},
        .custom => if (design.iconButton(c, "sb-section", .more, self.list_menu.isOpenFor(section.tag), sys, sys.fmt(c, "More about {s}", .{section.label(self.ownSections(c.alloc()))}))) self.list_menu.open(c, section.tag),
        .direct => if (design.iconButton(c, "sb-new-message", .message_plus, false, sys, sys.t("New message"))) self.new_message.open(c, ""),
        .rooms => if (design.iconButton(c, "sb-new-room", .plus, self.create_menu.isOpenFor("sb-new-room"), sys, sys.t("Create or join a room"))) self.create_menu.openFrom(c, .rooms, "sb-new-room"),
    }
}

/// The heading of a joined child sub-space category in the room list, which folds its rooms.
fn viewSubSpaceSection(self: *Workspace, c: *ui.Context, sys: design.System, sub: Inbox.Space, rooms: []const *const Inbox.Room, is_live: bool) void {
    const tk = sys.tokens;
    const is_filtered = self.isFiltered();
    const is_folded = self.isFoldedSubSpace(sub.id);
    const title = design.clip(sub.title);
    ui.key(c, c.print("subspace:{s}", .{sub.id}));
    const row = ui.div(c).row().wFull().h(heading_height).itemsCenter().gap(6);
    defer {
        row.end();
        if (is_live) if (ContextMenu.asked(c, row)) |at| self.openRoomMenu(c, sub.id, at);
    }
    {
        var unread: u64 = 0;
        var mentions: u64 = 0;
        var marked = false;
        if (is_folded) for (rooms) |room| {
            marked = marked or room.marked_unread;
            unread += room.notification_count;
            mentions += room.highlight_count;
        };
        var heading = ui.div(c).row().grow().minW(0).h(24).px(4).itemsCenter().gap(4).rounded(sys.radius);
        if (!is_filtered) {
            heading = heading.control();
            if (ui.dragging(c) == null) _ = heading.hover(tk.surface_high);
        }
        defer heading.end();
        if (is_filtered) {
            ui.access.describe(c, heading.index, .{ .role = .static_text, .label = c.print("{s}, {d}", .{ title, rooms.len }), .header = true, .level = 3 });
        } else {
            const rollup: Text = if (!is_folded)
                ""
            else if (mentions > 0)
                sys.count(c, mentions, ", 1 mention", ", {d} mentions")
            else if (unread > 0)
                sys.count(c, unread, ", 1 new", ", {d} new")
            else if (marked)
                sys.t(", Marked as unread")
            else
                "";
            ui.access.describe(c, heading.index, .{ .role = .button, .label = c.print("{s} {s}, {d}{s}", .{ if (is_folded) sys.t("Show") else sys.t("Fold"), title, rooms.len, rollup }) });
        }
        design.icon(c, if (is_folded) .chevron_right else .chevron_down, 12, tk.on_surface_variant);
        ui.text(c, title, .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.text(c, c.print("{d}", .{rooms.len}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        if (is_folded) {
            if (mentions > 0) design.badge(c, sys, c.print("@{d}", .{mentions}), tk.mention, tk.on_mention, null) else if (unread > 0) design.badge(c, sys, sys.fmt(c, "{d} new", .{unread}), tk.surface_highest, sys.theme.text, null) else if (marked) design.unreadDot(c, sys);
        }
        if (!is_filtered and c.interact(heading.index, .{ .focusable = true }).clicked) {
            self.settings.sections.toggleSubSpace(sub.id);
            c.changed = true;
        }
    }
    if (is_live and sub.can_add) {
        const is_open = self.create_menu.isOpenFor(sub.id);
        if (design.iconButton(c, "sb-sub-new-room", .plus, is_open, sys, sys.fmt(c, "Create or join in {s}", .{title}))) self.create_menu.openForSpace(c, .all, sub.id);
    }
}

/// `at` is null for the button that was just used.
fn openRoomMenu(self: *Workspace, c: *ui.Context, id: Text, at: ?ui.Rect) void {
    if (!self.worker.ready) return;
    self.room_menu.open(c, id);
    if (at) |rect| self.room_menu.at = rect;
}

fn openExport(self: *Workspace, c: *ui.Context, io: std.Io, id: Text) void {
    self.export_chat.open(io, c, id, std.mem.eql(u8, id, self.selected orelse ""));
}

fn setTag(self: *Workspace, c: *const ui.Context, change: Inbox.Action.SetTag) void {
    if (self.submitFrom(self.herePlace(c), .{ .set_tag = change })) |action_id|
        self.echoes.setTag(change, action_id)
    else
        self.setNotice(self.herePlace(c), .failed, self.t("Could not change the section."));
}

/// The sections that Element has too, with what is on its way.
fn ownSections(self: *Workspace, a: std.mem.Allocator) []const Inbox.ElementSections.Section {
    return self.echoes.ownSections(a, self.worker.rooms.sections, self.worker.syncs);
}

/// False if it could not be started, which the user is told.
fn changeSection(self: *Workspace, c: *const ui.Context, change: Inbox.ElementSections.Change) bool {
    if (self.submitFrom(self.herePlace(c), .{ .change_section = change })) |action_id| {
        self.echoes.setSection(change, action_id) catch {};
        return true;
    }
    self.setNotice(self.herePlace(c), .failed, self.t("Could not change the section."));
    return false;
}

/// Makes a section and returns its tag.
fn newSection(self: *Workspace, c: *ui.Context, io: std.Io, name: Text) ?Text {
    const tag = Inbox.ElementSections.newTag(io, c.alloc()) catch return null;
    return if (self.changeSection(c, .{ .create = .{ .tag = tag, .name = name } })) tag else null;
}

/// The user's own section that the room is taken out of stays, also when it was made on another device.
fn keepSection(self: *Workspace, room: Inbox.Room) void {
    const section: Section = .of(room);
    if (section.kind == .custom and !Inbox.ElementSections.isTag(section.tag)) _ = self.settings.sections.create(section.tag);
}

/// Puts the room in the section, and out of those that would hide it there.
fn moveTo(self: *Workspace, c: *const ui.Context, room: Inbox.Room, section: Section) void {
    if (section.eql(.of(room))) return;
    self.keepSection(room);
    switch (section.kind) {
        // Its own sections wait for when it is none of these anymore.
        .favourites => return self.setPriority(c, room.id, room, .favourite, true),
        .low_priority => return self.setPriority(c, room.id, room, .low, true),
        .custom => for (room.tags) |tag| {
            if (std.mem.eql(u8, tag, section.tag)) break;
        } else self.setTag(c, .{ .room_id = room.id, .tag = section.tag, .on = true }),
        .direct, .rooms => {},
    }
    for (room.tags) |tag| if (!std.mem.eql(u8, tag, section.tag)) self.setTag(c, .{ .room_id = room.id, .tag = tag, .on = false });
    if (room.favourite) self.setTag(c, .{ .room_id = room.id, .tag = Inbox.RoomActions.favourite_tag, .on = false });
    if (room.low_priority) self.setTag(c, .{ .room_id = room.id, .tag = Inbox.RoomActions.low_priority_tag, .on = false });
}

/// A favourite has no low priority, and the other way round. `room` is null for a Space.
fn setPriority(self: *Workspace, c: *const ui.Context, id: Text, room: ?Inbox.Room, priority: enum { favourite, low }, on: bool) void {
    const favourite = Inbox.RoomActions.favourite_tag;
    const low = Inbox.RoomActions.low_priority_tag;
    if (on) if (room) |r| {
        self.keepSection(r);
        if (priority == .low and r.favourite) self.setTag(c, .{ .room_id = id, .tag = favourite, .on = false });
        if (priority == .favourite and r.low_priority) self.setTag(c, .{ .room_id = id, .tag = low, .on = false });
    };
    self.setTag(c, .{ .room_id = id, .tag = if (priority == .low) low else favourite, .on = on });
}

/// Puts a favourite Space before or after its neighbour, and tells the server each place that is new.
fn moveSpace(self: *Workspace, c: *ui.Context, spaces: []const Inbox.Space, id: Text, up: bool) void {
    var favourites: std.ArrayList(Inbox.Space) = .empty;
    for (spaces) |space| if (space.favourite) favourites.append(c.alloc(), space) catch return;
    const items = favourites.items;
    const at = for (items, 0..) |space, index| {
        if (std.mem.eql(u8, space.id, id)) break index;
    } else return;
    if (if (up) at == 0 else at + 1 >= items.len) return;
    std.mem.swap(Inbox.Space, &items[at], &items[if (up) at - 1 else at + 1]);
    for (items, 1..) |space, place| {
        // Even steps, so that the next move only changes two.
        const order = @as(f64, @floatFromInt(place)) / @as(f64, @floatFromInt(items.len + 1));
        if (space.favourite_order != null and std.math.approxEqAbs(f64, space.favourite_order.?, order, 1e-9)) continue;
        self.setTag(c, .{ .room_id = space.id, .tag = Inbox.RoomActions.favourite_tag, .on = true, .order = order });
    }
}

/// Lists the room as a direct chat with someone who is in it, or as none.
fn markDirect(self: *Workspace, c: *const ui.Context, room: Inbox.Room, me: Text, on: bool) void {
    // ponytail: the first of several others, and alone the user. Ask whom, if group chats need it.
    const other = for (room.members) |member| {
        if (!std.mem.eql(u8, member.user_id, me)) break member.user_id;
    } else me;
    if (self.submitFrom(self.herePlace(c), .{ .mark_direct = .{ .room_id = room.id, .user_id = if (on) other else null } }) == null)
        self.setNotice(self.herePlace(c), .failed, self.t("Could not change the direct messages."));
}

fn viewSectionDialog(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, rooms: []const Inbox.Room) void {
    const own = self.ownSections(c.alloc());
    const answer = self.sections.view(c, sys, own) orelse return;
    const kept = &self.settings.sections;
    switch (answer) {
        .create => |new| {
            const known: ?Text = for (own) |section| {
                if (std.mem.eql(u8, section.name, new.name)) break section.tag;
            } else null;
            const tag = known orelse self.newSection(c, io, new.name);
            if (new.room) |id| {
                if (tag) |to| if (findRoom(rooms, id)) |room| self.moveTo(c, room, .{ .kind = .custom, .tag = to });
            } else {
                // A filter hides sections without a room, and this one has none yet.
                self.room_filter = .all;
                self.query.set("");
            }
        },
        .rename => |new| if (Inbox.ElementSections.isTag(new.from)) {
            if (!std.mem.eql(u8, new.name, Sections.nameOf(own, new.from))) _ = self.changeSection(c, .{ .rename = .{ .tag = new.from, .name = new.name } });
        } else if (self.newSection(c, io, new.name)) |to| {
            // One that is only a tag becomes one that Element knows.
            for (rooms) |room| if (hasTag(room, new.from)) {
                self.setTag(c, .{ .room_id = room.id, .tag = to, .on = true });
                self.setTag(c, .{ .room_id = room.id, .tag = new.from, .on = false });
            };
            kept.forget(new.from);
        },
        .delete => |tag| {
            for (rooms) |room| if (hasTag(room, tag)) self.setTag(c, .{ .room_id = room.id, .tag = tag, .on = false });
            if (Inbox.ElementSections.isTag(tag)) _ = self.changeSection(c, .{ .delete = tag }) else kept.forget(tag);
        },
    }
    self.sections.close(c);
}

fn hasTag(room: Inbox.Room, tag: Text) bool {
    for (room.tags) |known| if (std.mem.eql(u8, known, tag)) return true;
    return false;
}

/// The menu of the room list, or of one of the user's own sections.
fn viewListMenu(self: *Workspace, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, space: ?Inbox.Space, is_live: bool) void {
    if (self.list_menu.at == null) return;
    if (self.isModal()) return self.list_menu.close(c);
    if (self.list_menu.isOpenFor(empty_list)) return self.viewEmptyMenu(c, sys, rooms, space, is_live);
    if (!self.list_menu.isOpenFor(whole_list)) {
        const tags = Sections.customTags(c.alloc(), rooms, &self.settings.sections, self.ownSections(c.alloc())) catch &.{};
        for (self.settings.sections.all()) |kind| for (if (kind == .custom) tags else &[_]Text{""}) |tag| {
            const section: Section = .{ .kind = kind, .tag = tag };
            if (self.list_menu.isOpenFor(sectionOwner(c, section))) return self.viewSectionMenu(c, sys, section, rooms, tags.len > 0, space);
        };
        return self.list_menu.close(c);
    }
    const Choice = enum { overview, invite, settings, leave, home, explore, section, read, filters };
    const in_space = space != null;
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        .{ in_space, .overview, .{ .label = sys.t("Space overview"), .icon = .spaces } },
        .{ in_space and is_live, .invite, .{ .label = sys.t("Invite people"), .icon = .user_plus } },
        .{ in_space and is_live, .settings, .{ .label = sys.t("Space settings"), .icon = .settings } },
        .{ in_space, .leave, .{ .label = sys.t("Show all rooms"), .icon = .forum } },
        .{ !in_space, .home, .{ .label = sys.t("Go to Home"), .icon = .home } },
        .{ !in_space, .explore, .{ .label = sys.t("Explore public rooms"), .icon = .compass } },
        .{ is_live, .section, .{ .label = sys.t("New section…"), .icon = .folder, .apart = true } },
        .{ is_live and !in_space, .read, .{ .label = sys.t("Mark all as read"), .icon = .check_circle } },
        .{ true, .filters, .{ .label = sys.t("Filters"), .icon = .filter, .on = self.settings.list_filters, .apart = true } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    const chosen = self.list_menu.view(c, sys, if (space) |s| design.clip(s.title) else sys.t("Room list"), entries[0..n]) orelse return;
    switch (choices[chosen]) {
        .overview => self.main_view = .space_overview,
        .invite => self.invite.open(c, space.?.id),
        .settings => self.manage(space.?.id, .general),
        .leave => self.leaveSpace(c),
        .home => self.main_view = .home,
        .explore => self.main_view = .space_overview,
        .section => self.sections.open(c, null),
        .read => self.markAllRead(c, rooms),
        .filters => self.toggleFilters(),
    }
    c.changed = true;
}

/// The owner of the menu of the whole list, which is no name of a tag.
const whole_list = "\x00";
/// The same for the part of the list that has nothing in it.
const empty_list = "\x01";

fn sectionOwner(c: *ui.Context, section: Section) Text {
    return if (section.kind == .custom) section.tag else c.print("\x00{t}", .{section.kind});
}

/// What can be made here, for a right-click beside the rooms.
fn viewEmptyMenu(self: *Workspace, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, space: ?Inbox.Space, is_live: bool) void {
    const Choice = enum { message, room, subspace, add_room, add_space, section, space, join, explore, read, filters };
    const can_add = if (space) |s| s.can_add else false;
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        .{ is_live, .message, .{ .label = sys.t("New message"), .icon = .message_plus } },
        .{ true, .room, .{ .label = if (can_add) sys.t("New room in this Space") else sys.t("New room"), .icon = .plus } },
        .{ can_add, .subspace, .{ .label = sys.t("New sub-space in this Space"), .icon = .spaces } },
        .{ can_add, .add_room, .{ .label = sys.t("Add an existing room"), .icon = .link } },
        .{ can_add, .add_space, .{ .label = sys.t("Add an existing Space"), .icon = .link } },
        .{ is_live, .section, .{ .label = sys.t("New section…"), .icon = .folder } },
        .{ true, .space, .{ .label = sys.t("New Space"), .icon = .spaces } },
        .{ true, .join, .{ .label = sys.t("Join a room by address"), .icon = .link, .apart = true } },
        .{ space == null, .explore, .{ .label = sys.t("Explore public rooms"), .icon = .compass } },
        .{ is_live and space == null, .read, .{ .label = sys.t("Mark all as read"), .icon = .check_circle, .apart = true } },
        .{ true, .filters, .{ .label = sys.t("Filters"), .icon = .filter, .on = self.settings.list_filters, .apart = space != null or !is_live } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    const chosen = self.list_menu.view(c, sys, if (space) |s| design.clip(s.title) else sys.t("Room list"), entries[0..n]) orelse return;
    switch (choices[chosen]) {
        .message => self.new_message.open(c, ""),
        .room => self.create.open(c, .room, if (can_add) space.?.id else null),
        .subspace => self.create.open(c, .space, space.?.id),
        .add_room => self.create.open(c, .add_rooms, space.?.id),
        .add_space => self.create.open(c, .add_spaces, space.?.id),
        .section => self.sections.open(c, null),
        .space => self.create.open(c, .space, null),
        .join => self.create.open(c, .join, null),
        .explore => self.main_view = .space_overview,
        .read => self.markAllRead(c, rooms),
        .filters => self.toggleFilters(),
    }
    c.changed = true;
}

/// Fold, move, fill, rename and delete a section, as far as that goes for its kind.
fn viewSectionMenu(self: *Workspace, c: *ui.Context, sys: design.System, section: Section, rooms: []const Inbox.Room, has_own: bool, space: ?Inbox.Space) void {
    const Choice = enum { fold, up, down, message, room, join, rename, delete };
    const is_own = section.kind == .custom;
    const can_change = self.worker.ready;
    // Only past what the list shows, or nothing would seem to happen.
    var above: ?Sections.Kind = null;
    var below: ?Sections.Kind = null;
    const order = &self.settings.sections.order;
    if (std.mem.findScalar(Sections.Kind, order, section.kind)) |here| for (order, 0..) |kind, index| {
        const is_shown = switch (kind) {
            .direct => !self.isFiltered() and space == null or for (rooms) |room| {
                if (Section.of(room).kind == .direct) break true;
            } else false,
            .rooms => !self.isFiltered() or for (rooms) |room| {
                if (Section.of(room).kind == .rooms) break true;
            } else false,
            .custom => has_own and for (rooms) |room| {
                if (Section.of(room).kind == .custom) break true;
            } else false,
            .favourites, .low_priority => for (rooms) |room| {
                if (Section.of(room).kind == kind) break true;
            } else false,
        };
        if (!is_shown) continue;
        if (index < here) above = kind;
        if (index > here and below == null) below = kind;
    };
    const offers = [_]struct { bool, Choice, design.MenuEntry }{
        // A filter shows what is folded.
        .{ !self.isFiltered(), .fold, .{ .label = if (self.isFolded(section)) sys.t("Show section") else sys.t("Fold section"), .icon = if (self.isFolded(section)) .chevron_down else .chevron_right } },
        .{ above != null, .up, .{ .label = sys.t("Move up"), .icon = .chevron_up } },
        .{ below != null, .down, .{ .label = sys.t("Move down"), .icon = .chevron_down } },
        .{ can_change and section.kind == .direct, .message, .{ .label = sys.t("New message"), .icon = .message_plus, .apart = true } },
        .{ can_change and is_own, .room, .{ .label = sys.t("New room in this section"), .icon = .plus, .apart = true } },
        .{ can_change and section.kind == .rooms, .room, .{ .label = sys.t("New room"), .icon = .plus, .apart = true } },
        .{ can_change and section.kind == .rooms, .join, .{ .label = sys.t("Join a room by address"), .icon = .link } },
        .{ is_own, .rename, .{ .label = sys.t("Rename section"), .icon = .edit } },
        .{ is_own, .delete, .{ .label = sys.t("Delete section"), .icon = .trash, .apart = true, .danger = true } },
    };
    var entries: [offers.len]design.MenuEntry = undefined;
    var choices: [offers.len]Choice = undefined;
    var n: usize = 0;
    for (offers) |offer| if (offer[0]) {
        choices[n] = offer[1];
        entries[n] = offer[2];
        n += 1;
    };
    if (n == 0) return self.list_menu.close(c);
    const chosen = self.list_menu.view(c, sys, section.title(sys, self.ownSections(c.alloc())), entries[0..n]) orelse return;
    switch (choices[chosen]) {
        .fold => self.settings.sections.toggle(section),
        .up => self.settings.sections.place(section.kind, above.?),
        .down => self.settings.sections.place(section.kind, below.?),
        .message => self.new_message.open(c, ""),
        .room => if (is_own) self.create.openIn(c, section.tag) else self.create.open(c, .room, if (space) |s| if (s.can_add) s.id else null else null),
        .join => self.create.open(c, .join, null),
        .rename => self.sections.openRename(c, section.tag, self.ownSections(c.alloc())),
        .delete => self.sections.openDelete(c, section.tag),
    }
    c.changed = true;
}

/// Tells the server that the newest event of every unread room was read.
fn markAllRead(self: *Workspace, c: *const ui.Context, rooms: []const Inbox.Room) void {
    const place = self.herePlace(c);
    self.marked_here = false;
    for (rooms) |room| {
        if (room.marked_unread) self.setMarked(room.id, false, place);
        const last = room.last_event_id orelse continue;
        if (!self.echoes.markRead(room)) continue;
        const is_public = self.settings.send_read_receipts;
        if (self.submitFrom(place, .{ .set_read_markers = .{
            .room_id = room.id,
            .fully_read = last,
            .read = if (is_public) last else null,
            .read_private = if (is_public) null else last,
        } }) == null) {
            self.echoes.readFailed(room.id);
            return self.setNotice(place, .failed, self.t("Could not mark all rooms as read."));
        }
    }
}

/// What can be done with a person, on their name or picture.
fn viewPersonMenu(self: *Workspace, c: *ui.Context, sys: design.System, me: Text) void {
    const menu = &self.moderation.person_menu;
    const user_id = menu.user orelse return;
    const target_room = menu.room orelse (if (self.moderation.env) |env| env.room else return menu.close(c));
    const place = self.findPlace(target_room);
    const members = if (place) |p| p.room.members else &.{};
    const is_me = std.mem.eql(u8, user_id, me);
    const same_room = if (self.moderation.env) |env| std.mem.eql(u8, env.room, target_room) else false;
    // Only of this person in the matching room, as the worker answers later.
    const member = if (!self.moderation.isChecked(&self.worker, target_room))
        null
    else if (self.moderation.stateFor(&self.worker, target_room)) |found|
        if (found.member) |m| if (std.mem.eql(u8, m.user_id, user_id)) m else null else null
    else
        null;
    const crypto_ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
    const target_can_send = !self.hasDialog() and if (place) |p| p.room.tombstone == null and (!p.room.encrypted or crypto_ready) else false;
    const is_composing = if (menu.room != null)
        target_can_send
    else
        same_room and self.main_view == .timeline and target_can_send and if (self.message_actions.env) |actions| actions.can_send else false;
    const voice_session: ?*Rtc.RtcSession = if (self.rtc) |*host|
        if (host.session.isIn(target_room) and host.session.isActive()) &host.session else null
    else
        null;
    const voice: ?@import("ui/PersonMenu.zig").Voice = if (voice_session) |session| .{
        .is_muted = if (is_me) !session.microphone else session.isPeerMuted(user_id),
    } else null;
    const choice = menu.view(c, sys, .{
        .name = design.personName(c, members, user_id),
        .is_me = is_me,
        .can_mention = is_composing and !is_me,
        .can_kick = if (member) |m| m.kick != .denied else false,
        .can_ban = if (member) |m| m.ban != .denied else false,
        .voice = voice,
    }) orelse return;
    // Closing frees `user` and `room`.
    const id = c.print("{s}", .{user_id});
    const room_id = c.print("{s}", .{target_room});
    const pane: MessageActions.Pane = if (menu.in_thread) .thread else .room;
    menu.close(c);
    switch (choice) {
        .profile => self.openPersonInRoom(c, room_id, id, .profile),
        .message => {
            self.moderation.select(id);
            self.moderation.wants_message = true;
        },
        .mention => if (same_room and pane == .thread) {
            self.message_actions.setInsert(.thread, c.print("{s} ", .{id}));
        } else {
            self.openPersonInRoom(c, room_id, id, .mention);
        },
        .copy_id => c.clipboard.write(c.clipboard.ctx, id),
        .toggle_mute => if (voice_session) |session| {
            if (is_me) session.setMicrophone(!session.microphone) else session.setPeerMuted(id, !session.isPeerMuted(id));
        },
        // The card asks first.
        .kick, .ban => self.openPersonInRoom(c, room_id, id, if (choice == .kick) .kick else .ban),
    }
    c.changed = true;
}

fn toggleFilters(self: *Workspace) void {
    self.settings.list_filters = !self.settings.list_filters;
    // Nothing would tell what hides the other rooms.
    if (!self.settings.list_filters) self.room_filter = .all;
}

fn viewRoomMenu(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, me: Text) void {
    if (self.room_menu.id == null) return;
    // Gone with whatever took the window.
    if (self.quick_switcher_open or self.command_palette_open or self.hasDialog()) return self.room_menu.close(c);
    const spaces = self.echoes.spaces(c.alloc(), self.worker.rooms.spaces, self.worker.syncs);
    const rooms = self.echoes.rooms(c.alloc(), self.worker.rooms.items, self.worker.syncs);
    const choice = self.room_menu.view(c, sys, .{
        .rooms = rooms,
        .spaces = spaces,
        .sections = &self.settings.sections,
        .own_sections = self.ownSections(c.alloc()),
    }) orelse return;
    // Closing frees it.
    const id = c.print("{s}", .{self.room_menu.id.?});
    self.room_menu.close(c);
    const space = findSpace(spaces, id);
    const is_space = space != null;
    const room = findRoom(rooms, id);
    switch (choice) {
        .details => self.showSpace(id),
        .open => if (space) |s| self.openSpace(rooms, s) else self.goToRoom(id),
        .favourite => |on| self.setPriority(c, id, room, .favourite, on),
        .low_priority => |on| self.setPriority(c, id, room, .low, on),
        // The menu is gone with what it lists.
        .section => |section| if (room) |r| self.moveTo(c, r, section),
        .new_section => self.sections.open(c, id),
        .marked_unread => |unread| {
            self.setMarked(id, unread, self.herePlace(c));
            // The next frame takes it back where the room is out of sight.
            if (std.mem.eql(u8, self.selected orelse "", id)) self.marked_here = unread;
        },
        .move => |way| self.moveSpace(c, spaces, id, way == .up),
        .direct => |on| if (room) |r| self.markDirect(c, r, me, on),
        .notify => |mode| self.setNotifyMode(id, mode, self.herePlace(c)),
        .link => |link| if (self.submitFrom(self.herePlace(c), .{ .link_child = .{ .space_id = link.space, .room_id = id, .linked = link.linked } })) |act_id| {
            if (link.linked) self.cancelPendingUnlinks(link.space, id);
            self.echoes.setLink(link.space, id, link.linked, act_id);
        } else {
            self.setNotice(self.herePlace(c), .failed, sys.t("Could not change the Space."));
        },
        .create_room, .create_space, .add_room, .add_space => self.create.open(c, switch (choice) {
            .create_room => .room,
            .create_space => .space,
            .add_room => .add_rooms,
            .add_space => .add_spaces,
            else => unreachable,
        }, id),
        .invite => self.invite.open(c, id),
        .settings => self.manage(id, .general),
        .export_chat => self.openExport(c, io, id),
        .copy_link => c.clipboard.write(c.clipboard.ctx, MessageActions.roomLink(c, id, me)),
        .copy_id => c.clipboard.write(c.clipboard.ctx, id),
        .leave => if (self.submitFrom(self.herePlace(c), .{ .leave_room = .{ .room_id = id } })) |action_id| {
            if (!is_space) self.echoes.leave(id, action_id);
        } else self.setNotice(self.herePlace(c), .failed, sys.t("Could not leave.")),
    }
    c.changed = true;
}

fn viewCreateMenu(self: *Workspace, c: *ui.Context, sys: design.System, spaces: []const Inbox.Space, space: ?Inbox.Space, is_live: bool) void {
    if (self.quick_switcher_open or self.command_palette_open or self.hasDialog()) return self.create_menu.close(c);
    const target_space = if (self.create_menu.space_id) |sid| findSpace(spaces, sid) orelse return self.create_menu.close(c) else space;
    switch (self.create_menu.view(c, sys, .{ .space = target_space, .is_live = is_live }) orelse return) {
        .message => self.new_message.open(c, ""),
        .room, .call => |kind| self.create.open(c, if (kind == .room) .room else .call, if (target_space) |s| if (s.can_add) s.id else null else null),
        .space => self.create.open(c, .space, null),
        .subspace => self.create.open(c, .space, target_space.?.id),
        .join => self.create.open(c, .join, null),
        .add_room => self.create.open(c, .add_rooms, target_space.?.id),
        .add_space => self.create.open(c, .add_spaces, target_space.?.id),
        .invite => self.invite.open(c, target_space.?.id),
        .explore => {
            if (target_space != null) self.selectSpace(null);
            self.main_view = .space_overview;
        },
    }
    c.changed = true;
}

/// Opens the settings of a room or a Space over the page, which stays as it is.
pub fn manage(self: *Workspace, id: Text, tab: Moderation.FullTab) void {
    const copy = gpa.dupe(u8, id) catch return;
    if (self.managed_id) |old| gpa.free(old);
    self.managed_id = copy;
    self.manage_tab = tab;
}

const Managed = struct { room: *const Inbox.Room, is_space: bool };

/// Null too once it was left.
fn findManaged(self: *const Workspace) ?Managed {
    return self.findPlace(self.managed_id orelse return null);
}

/// The room or Space with this ID, while the user is in it.
fn findPlace(self: *const Workspace, id: Text) ?Managed {
    for (self.worker.rooms.items) |*room| if (std.mem.eql(u8, room.id, id)) return .{ .room = room, .is_space = false };
    for (self.worker.rooms.spaces) |*space| if (std.mem.eql(u8, space.id, id)) return .{ .room = &space.room, .is_space = true };
    return null;
}

fn closeManaged(self: *Workspace, c: *ui.Context) void {
    if (self.managed_id) |id| gpa.free(id) else return;
    self.managed_id = null;
    self.moderation.leave();
    self.settleFocus(c);
    c.changed = true;
}

fn returnToCall(self: *Workspace, id: Text) void {
    self.goToRoom(id);
    if (std.mem.eql(u8, self.selected orelse "", id)) {
        self.showCall(true);
    } else if (std.mem.eql(u8, self.pending_select orelse "", id)) {
        self.pending_call_view = true;
    }
}

fn goToRoom(self: *Workspace, id: Text) void {
    if (!std.mem.eql(u8, self.selected orelse "", id)) self.queueSelect(id) else self.opened(id);
    self.show_room = true;
    self.main_view = .timeline;
}

/// Goes to the room that was last open in the Space, or stays in the open one if it is in there too.
/// Without either, the page of the Space is where to choose one.
fn openSpace(self: *Workspace, rooms: []const Inbox.Room, space: Inbox.Space) void {
    self.openSpaceMode(rooms, space, .navigate);
}

fn openSpaceMode(self: *Workspace, rooms: []const Inbox.Room, space: Inbox.Space, mode: SpaceNav) void {
    if (!std.mem.eql(u8, self.space_id orelse "", space.id)) self.selectSpaceMode(space.id, mode);
    self.room_filter = .all;
    for ([_]?Text{ self.last_space_room.get(space.id), self.selected }) |candidate| {
        const id = candidate orelse continue;
        if (space.contains(id) and findRoom(rooms, id) != null) return self.goToRoom(id);
    }
    self.main_view = .space_overview;
}

/// The page of the open Space, and from there back to the conversation if that is of the Space too.
fn toggleOverview(self: *Workspace, space: Inbox.Space) void {
    if (self.main_view != .space_overview) {
        self.main_view = .space_overview;
    } else if (space.contains(self.selected orelse "")) self.goToRoom(self.selected.?);
}

/// Puts the room first among those that were open.
fn noteRecent(self: *Workspace, id: Text) void {
    const hash = std.hash.Wyhash.hash(0, id);
    const recent = &self.recent_rooms;
    if (recent[0] == hash) return;
    const at = std.mem.findScalar(u64, recent, hash) orelse recent.len - 1;
    std.mem.copyBackwards(u64, recent[1 .. at + 1], recent[0..at]);
    recent[0] = hash;
}

/// The page of an invite, which stays until it is answered or gone.
pub fn showInvite(self: *Workspace, id: Text) void {
    const copy = gpa.dupe(u8, id) catch return;
    if (self.invite_open) |old| gpa.free(old);
    self.invite_open = copy;
    self.main_view = .invite;
}

fn findInvite(self: *const Workspace, id: ?Text) ?Inbox.Invite {
    for (self.worker.rooms.invites) |invite| if (std.mem.eql(u8, invite.room_id, id orelse return null)) return invite;
    return null;
}

/// Notes the open room, for when the user is back in the Space.
fn rememberRoom(self: *Workspace, space: Inbox.Space, room_id: Text) void {
    if (!space.contains(room_id)) return;
    if (self.last_space_room.getPtr(space.id)) |last| {
        if (std.mem.eql(u8, last.*, room_id)) return;
        const copy = gpa.dupe(u8, room_id) catch return;
        gpa.free(last.*);
        last.* = copy;
        return;
    }
    const key = gpa.dupe(u8, space.id) catch return;
    const copy = gpa.dupe(u8, room_id) catch return gpa.free(key);
    self.last_space_room.put(gpa, key, copy) catch {
        gpa.free(key);
        gpa.free(copy);
    };
}

pub fn showSpace(self: *Workspace, id: Text) void {
    if (!std.mem.eql(u8, self.space_id orelse "", id)) self.selectSpace(id);
    self.main_view = .space_overview;
}

fn viewSpacesRail(
    self: *Workspace,
    c: *ui.Context,
    sys: design.System,
    total_mentions: u64,
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
) void {
    const tk = sys.tokens;
    ui.key(c, "ws-rail");
    const rail = ui.div(c).column().w(design.space.rail).hFull().bg(tk.surface_lowest).py(12).itemsCenter().gap(8);
    defer {
        rail.end();
        if (ContextMenu.asked(c, rail)) |at| self.create_menu.openAt(c, .all, at);
    }

    if (design.railButton(c, "rail-home", .home, null, self.main_view == .home or (self.main_view == .timeline and self.space_id == null and self.room_filter != .direct), 0, false, sys, sys.t("Home"))) {
        if (self.space_id != null or self.room_filter != .all) {
            self.selectSpace(null);
            self.room_filter = .all;
            self.main_view = .timeline;
        } else {
            self.main_view = if (self.main_view == .home) .timeline else .home;
        }
    }

    ui.div(c).w(24).h(1).bg(tk.surface_highest).end();

    {
        // Scrolls, so many Spaces cannot push the buttons below off the window.
        const list = ui.div(c).column().maxH(@max(36, c.size.h - 272)).scrollY().itemsCenter().gap(8);
        defer list.end();
        for (spaces, 0..) |space, index| {
            if (!space.top_level and !space.favourite) continue;
            // The favourites come first, in a group of their own.
            if (index > 0 and spaces[index - 1].favourite and !space.favourite) ui.div(c).w(24).h(1).bg(tk.surface_highest).end();
            const current = std.mem.eql(u8, self.space_id orelse "", space.id);
            const key = c.print("rail-space:{s}", .{space.id});
            // One item of the rail is lit: a screen that has its own is not the Space.
            const lit = current and switch (self.main_view) {
                .timeline, .space_overview, .search => true,
                .home, .notifications, .media_files, .invite => false,
            };
            ui.key(c, c.print("rail-box:{s}", .{space.id}));
            const box = ui.div(c);
            const clicked = design.railPicture(c, key, null, monogram(c, space.title), lit, 0, false, sys, c.print("{s}", .{design.clip(space.title)}), &self.avatars, space.avatar_url);
            if (space.favourite) {
                const mark = ui.div(c).absolute().offset(24, 24).size(14, 14).roundedFull().bg(tk.surface_lowest).center();
                design.icon(c, .star, 10, tk.on_surface_variant);
                mark.end();
            }
            box.end();
            if (ContextMenu.asked(c, box)) |at| self.openRoomMenu(c, space.id, at);
            if (clicked) if (current) self.toggleOverview(space) else self.openSpace(rooms, space);
        }
        for (self.worker.rooms.invites) |invite| if (invite.is_space) {
            ui.key(c, c.print("rail-invite-box:{s}", .{invite.room_id}));
            const box = ui.div(c);
            defer box.end();
            const lit = self.main_view == .invite and std.mem.eql(u8, self.invite_open orelse "", invite.room_id);
            const heading = Invites.displayTitle(invite, sys);
            const clicked = design.railPicture(c, "rail-invite", null, monogram(c, heading), lit, 0, false, sys, sys.fmt(c, "Invite to {s}", .{heading}), &self.avatars, invite.avatar_url);
            design.alertMark(c, sys);
            if (clicked) self.showInvite(invite.room_id);
        };
    }
    ui.div(c).w(24).h(1).bg(tk.surface_highest).end();
    if (design.railButton(c, "rail-dms", .forum, null, self.main_view == .timeline and self.space_id == null and self.room_filter == .direct, 0, false, sys, sys.t("Direct messages"))) {
        // From another screen or a Space, the first click never turns the filter off.
        const on = self.main_view == .timeline and self.space_id == null and self.room_filter == .direct;
        self.leaveSpace(c);
        self.room_filter = if (on) .all else .direct;
        self.main_view = .timeline;
    }
    const bell_at = c.nodes.items.len;
    if (design.railButton(c, "rail-notifications", .bell, null, self.main_view == .notifications, total_mentions, false, sys, sys.t("Notifications"))) {
        self.main_view = if (self.main_view == .notifications) .timeline else .notifications;
    }
    design.tipKeys(c, sys, bell_at, sys.t("Notifications"), .notifications);
    if (design.railButton(c, "rail-add-space", .plus, null, self.create.is_open and self.create.kind == .space, 0, true, sys, sys.t("New Space"))) self.create.open(c, .space, null);
    ui.spacer(c);
    const is_hidden = self.settings.sidebars.is_list_hidden;
    const label = if (is_hidden) sys.t("Show the room list") else sys.t("Hide the room list");
    const at = c.nodes.items.len;
    if (design.railButton(c, "rail-list", if (sys.rtl) .panel_right else .panel_left, null, false, 0, false, sys, label)) self.perform(c, .room_list);
    design.tipKeys(c, sys, at, label, .room_list);
}

fn sideWidths(self: *const Workspace, c: *const ui.Context) Sidebars.Widths {
    return .of(self.settings.sidebars, c.size.w, self.settings.compact_sidebar, self.customization.font_scale);
}

/// The space at each side of the messages and the composer, at least `least`.
fn readingMargin(self: *const Workspace, c: *const ui.Context, least: f32) f32 {
    const widths = self.sideWidths(c);
    const around = if (c.size.w < design.space.compact_breakpoint) 0 else design.space.rail + widths.list + if (self.sidePlace(c) == .beside) widths.panel else 0;
    return @max(least, @round((c.size.w - around - design.space.reading_max) / 2));
}

/// Where the side panel is: beside the conversation, over a part of it, or in its place.
fn sidePlace(self: *const Workspace, c: *const ui.Context) enum { closed, beside, over, page } {
    if (c.size.w < design.space.compact_breakpoint) return if (self.side_page) .page else .closed;
    if (!self.side_panel_open) return .closed;
    return if (self.sideWidths(c).is_beside) .beside else .over;
}

fn openSide(self: *Workspace, c: *ui.Context, tab: SideTab) void {
    self.side_panel_tab = tab;
    if (c.size.w < design.space.compact_breakpoint) {
        self.side_page = true;
        // Nothing is typed into what the page covers.
        c.focus = 0;
    } else self.side_panel_open = true;
    c.changed = true;
}

fn closeSide(self: *Workspace) void {
    self.side_panel_open = false;
    self.side_page = false;
}

fn closePage(self: *Workspace, c: *ui.Context) void {
    self.side_page = false;
    c.focus = 0;
    c.changed = true;
}

fn showsSide(self: *const Workspace, c: *const ui.Context, tab: SideTab) bool {
    return self.sidePlace(c) != .closed and self.side_panel_tab == tab;
}

fn toggleSide(self: *Workspace, c: *ui.Context, tab: SideTab) void {
    if (self.showsSide(c, tab)) self.closeSide() else self.openSide(c, tab);
}

/// Below this width a docked side panel leaves too little room for the room header and media list.
const media_panel_min_w: f32 = 860;

/// Shows the media of the room beside the conversation, or on a screen of its own in narrow windows.
fn openMedia(self: *Workspace, c: *ui.Context) void {
    c.changed = true;
    if (c.size.w < media_panel_min_w) {
        self.main_view = .media_files;
        return;
    }
    self.main_view = .timeline;
    self.openSide(c, .files);
}

fn olderMedia(self: *const Workspace) MediaFiles.Older {
    if (self.selected == null) return .none;
    const reader = &self.media_reader;
    if (reader.loading_older or (reader.finished == 0 and !reader.failed)) return .loading;
    return if (reader.has_older) .offered else .none;
}

fn handleMedia(self: *Workspace, c: *ui.Context, sys: design.System, action: MediaFiles.Action) void {
    switch (action) {
        .none => return,
        .back => self.main_view = .timeline,
        .fetch => |content| self.requestPreview(c, sys, content),
        .save => |sv| self.openSaveDialogAndSave(sv.source, sv.filename),
        .show => |content| self.showPicture(c, sys, content),
        .load_older => _ = self.media_reader.loadOlder(),
    }
    c.changed = true;
}

/// A line of a list that leads somewhere, or that says what is set.
fn shortcutRow(c: *ui.Context, sys: design.System, kind: design.Icon, color: ui.Color, label: Text, value: ?Text) bool {
    const tk = sys.tokens;
    ui.key(c, label);
    const row = ui.div(c).row().wFull().h(40).px(12).gap(10).itemsCenter().hover(tk.surface_high).control();
    defer row.end();
    ui.access.describe(c, row.index, .{ .role = .button, .label = if (value) |text| c.print("{s}, {s}", .{ label, text }) else label });
    design.icon(c, kind, 16, color);
    const words = ui.div(c).row().grow().minW(0);
    ui.text(c, label, .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
    words.end();
    if (value) |text| ui.text(c, text, .{ .size = sys.size(.label), .color = tk.on_surface_variant }) else design.icon(c, if (sys.rtl) .chevron_left else .chevron_right, 14, tk.on_surface_variant);
    const it = c.interact(row.index, .{ .focusable = true });
    if (it.clicked) c.changed = true;
    return it.clicked;
}

/// Invites a user whose ID is known. The dialog finds the others.
fn viewInviteField(self: *Workspace, c: *ui.Context, sys: design.System, room: Inbox.Room) void {
    design.sectionTitle(c, sys, sys.t("Invite to room"));
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    const box = ui.div(c).w(0).grow().minW(0);
    const entered = ui.textField(c, &self.invite_input, .{ .label = sys.t("Invite to room"), .placeholder = "@user:server.org", .width = .fill, .size = sys.size(.body) }).submitted;
    box.end();
    self.trackEditId(self.invite_input.last_id);
    const pressed = ui.button(c, if (self.invite_action_id != null) sys.t("Inviting…") else sys.t("Invite"), .{ .variant = .primary, .size = sys.size(.body), .focusable = true }).clicked;
    if (!entered and !pressed or self.invite_action_id != null) return;
    const target = std.mem.trim(u8, self.invite_input.text(), " \t\r\n");
    if (target.len == 0) return;
    if (self.worker.inviteUser(room.id, target)) |aid| {
        self.invite_action_id = aid;
        self.setNotice(.ofRoom(room.id), .progress, sys.t("Sending invitation…"));
    } else self.setNotice(.ofRoom(room.id), .failed, sys.t("Could not send invitation."));
    c.changed = true;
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
    const place = self.sidePlace(c);
    const widths = self.sideWidths(c);
    if (place != .page) self.sidebars.handle(c, sys, .panel, widths, &self.settings.sidebars);
    // What is behind a page cannot be reached with Tab.
    if (place == .page) c.focusable_ids.clearRetainingCapacity();
    ui.key(c, "ws-side-panel");
    var panel = ui.div(c).column().hFull().bg(tk.surface_low);
    panel = if (place == .page) panel.wFull() else panel.w(widths.panel);
    if (place != .beside) panel = panel.occlude();
    if (place == .over) panel = panel.border(tk.outline_variant).borderW(1).shadowLg();
    defer panel.end();

    // Tabs, as high as the room header if the font leaves them room in one row
    {
        const hdr = ui.div(c).row().wFull().px(8).py(if (place == .page) 9 else 11).itemsCenter().gap(if (place == .page) 2 else 4).wrapRows(2).bg(tk.surface_low);
        if (place == .page and design.backButton(c, sys, "sp-back", true, "")) self.closePage(c);
        if (design.tabButton(c, "sp-details", sys.t("Details"), self.side_panel_tab == .details, sys)) self.side_panel_tab = .details;
        if (design.tabButton(c, "sp-members", sys.t("Members"), self.side_panel_tab == .members, sys)) self.side_panel_tab = .members;
        if (design.tabButton(c, "sp-media", sys.t("Files"), self.side_panel_tab == .files, sys)) self.side_panel_tab = .files;
        if (design.tabButton(c, "sp-threads", sys.t("Threads"), self.side_panel_tab == .threads, sys)) self.side_panel_tab = .threads;
        if (design.tabButton(c, "sp-pinned", sys.t("Pinned"), self.side_panel_tab == .pinned, sys)) self.side_panel_tab = .pinned;
        hdr.end();
    }
    design.hLine(c, tk.outline_variant);

    if (self.side_panel_tab == .threads) {
        const crypto_ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
        const read_only = is_preview or room.tombstone != null or (room.encrypted and !crypto_ready);
        const live: ?ThreadView.Live = if (is_preview or self.message_actions.env == null) null else blk: {
            var found: ThreadView.Live = .{
                .actions = &self.message_actions,
                .playback = &self.playback,
                .previews = &self.link_previews,
                .encrypted = room.encrypted,
                .can_load = !self.reader.loading_older and self.backfill_action_id == null and (self.reader.has_older or self.reader.has_server_gap),
            };
            const root = self.active_thread_root orelse if (self.threads.is_creating) new_thread else break :blk found;
            const entry = self.threadDraft(room.id, root) catch break :blk found;
            found.draft = &entry.draft.buffer;
            found.draft_key = entry.key;
            break :blk found;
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
                if (self.threadDraft(room.id, rid)) |entry| entry.draft.buffer.focus() else |_| {}
                c.changed = true;
            },
            .back_to_list => {
                self.setActiveThreadRoot(null);
                self.threads.restart(false);
                c.changed = true;
            },
            .begin => self.beginThread(c),
            .create => {
                self.createThread(c, io, room);
                c.changed = true;
            },
            .load_earlier => self.loadHistory(c, room.id),
            .jump => |event_id| {
                self.search.startJump(room.id, event_id);
                c.changed = true;
            },
            .save => |content| self.openSaveDialogAndSave(content.source, content.filename orelse content.body),
            .none => {},
        }
        return;
    }

    const panel_gap = 14;
    const scroll = ui.div(c).column().wFull().grow().scrollY().p(14).gap(panel_gap);
    defer scroll.end();

    switch (self.side_panel_tab) {
        .details => {
            {
                design.sectionTitle(c, sys, sys.t("Room"));
                const card = design.sectionCard(c, sys);
                defer card.end();
                {
                    const head = ui.div(c).row().wFull().itemsCenter().gap(8);
                    defer head.end();
                    design.roomIcon(c, sys, room.encrypted, room.is_call, 16);
                    const name = ui.div(c).column().grow().minW(0);
                    ui.text(c, room.title, .{ .size = sys.size(.title), .weight = .bold, .truncate = .ellipsis });
                    name.end();
                    if (is_preview) design.statusChip(c, sys, sys.t("Preview"), .neutral) else if (room.joined_member_count > 0) design.statusChip(c, sys, sys.count(c, room.joined_member_count, "1 member", "{d} members"), .neutral);
                }
                // The ID tells people nothing. The menu of the room copies it.
                if (room.aliases.len > 0) ui.text(c, design.clip(room.aliases[0]), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
                const topic = if (is_preview) sampleTopic(room.id) orelse "" else room.topic;
                if (topic.len > 0) ui.text(c, design.clipTo(topic, 500), .{ .size = sys.size(.label), .wrap = true, .max_lines = 6 });
            }

            if (!is_preview) self.viewInviteField(c, sys, room);

            if (room.notify_mode) |mode| if (Notifications.roomModeView(c, sys, mode)) |picked| {
                self.setNotifyMode(room.id, picked, .ofRoom(room.id));
                c.changed = true;
            };

            design.sectionTitle(c, sys, sys.t("Room shortcuts"));
            {
                const list = ui.div(c).column().wFull().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1).clip();
                defer list.end();
                if (!is_preview) {
                    if (shortcutRow(c, sys, if (room.favourite) .star_filled else .star, if (room.favourite) tk.lock else tk.on_surface_variant, sys.t("Favourite"), if (room.favourite) sys.t("On") else sys.t("Off"))) {
                        self.setPriority(c, room.id, room, .favourite, !room.favourite);
                    }
                    design.hLine(c, tk.outline_variant);
                    if (shortcutRow(c, sys, .users, tk.on_surface_variant, sys.t("Members and access"), null)) self.manage(room.id, .general);
                    design.hLine(c, tk.outline_variant);
                }
                if (shortcutRow(c, sys, .folder, tk.on_surface_variant, sys.t("Media and files"), null)) self.openMedia(c);
            }
            if (is_preview) return;
            // Its fields are in the dialog as long as that is open.
            if (self.managed_id == null and self.invite.room == null) self.moderation.settings(c, sys);

            const leaving = self.leave_action_id != null;
            ui.key(c, "sp-leave");
            const leave = ui.div(c).row().wFull().h(38).gap(8).center().rounded(sys.radius).border(tk.@"error").borderW(1).opacity(if (leaving) 0.6 else 1).hover(tk.error_container).control();
            const label = if (leaving) sys.t("Leaving…") else sys.t("Leave room");
            ui.access.describe(c, leave.index, .{ .role = .button, .label = label, .enabled = !leaving });
            design.icon(c, .log_out, 15, tk.@"error");
            ui.text(c, label, .{ .size = sys.size(.body), .weight = .semibold, .color = tk.@"error" });
            leave.end();
            if (c.interact(leave.index, .{ .focusable = true }).clicked and !leaving) {
                if (self.worker.leaveRoom(room.id)) |aid| {
                    self.leave_action_id = aid;
                    self.echoes.leave(room.id, aid);
                } else self.setNotice(.ofRoom(room.id), .failed, sys.t("Could not leave room."));
                c.changed = true;
            }
        },
        .members => {
            self.are_members_drawn = true;
            ui.text(c, sys.t("Room members"), .{ .size = sys.size(.label), .weight = .semibold, .color = tk.on_surface_variant });
            if (is_preview) {
                const sample_members = [_][2][]const u8{
                    .{ "M", "Morgan" },
                    .{ "S", "Sam" },
                    .{ "K", "Kim" },
                    .{ initial(user_id), sys.t("You (signed in)") },
                };
                for (sample_members) |m| {
                    ui.key(c, m[1]);
                    const row = ui.div(c).row().wFull().p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                    const av = ui.div(c).size(28, 28).rounded(sys.radius).bg(tk.surface_high).center();
                    ui.text(c, m[0], .{ .size = sys.size(.caption), .weight = .bold });
                    av.end();
                    const col = ui.div(c).column().grow().gap(1);
                    ui.text(c, m[1], .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
                    col.end();
                    row.end();
                }
            } else {
                const crypto_ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
                const own = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                const row = ui.div(c).row().wFull().gap(10).itemsCenter().control();
                const own_hit = c.interact(row.index, .{ .focusable = true });
                const presence = self.presence.own(&self.worker, user_id);
                c.addA11y(row.index, .button, if (presence) |entry| sys.fmt(c, "You (signed in), {s}", .{sys.tr(Presence.label(entry))}) else sys.t("You (signed in)"), "", false, true);
                const av = ui.div(c).size(28, 28).rounded(sys.radius).bg(tk.surface_high).center();
                self.avatars.view(c, av, user_id, initial(user_id), 28, sys.radius, 10);
                if (presence) |entry| Presence.mark(c, sys, entry.presence, 28);
                av.end();
                const col = ui.div(c).column().grow().minW(0).gap(1);
                ui.text(c, sys.t("You (signed in)"), .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
                col.end();
                if (self.moderation.badgeOf(c, sys, user_id)) |badge| Moderation.roleChip(c, sys, badge);
                row.end();
                if (own_hit.clicked) self.moderation.open(c, user_id);
                if (ContextMenu.asked(c, row)) |at| self.moderation.person_menu.open(c, user_id, at);
                own.end();

                const inspected_rect = c.rects.get(self.inspected_box);
                var others: Moderation.Others = .init(c, sys, room.members, user_id, .{
                    .box = scroll,
                    .gap = panel_gap,
                    // The padding, and the buttons with the gap before them.
                    .around = 2 * 8 + if (crypto_ready) 6 + design.lineHeight(c, sys, .caption, .medium) + sys.size(.caption) else 0,
                    .focus = self.member_focus,
                    .larger = if (self.inspected_devices) |insp| .{ .user_id = insp.user_id, .height = if (inspected_rect) |rect| rect.h else null } else null,
                });
                while (others.next(c)) |member| {
                    ui.key(c, c.print("mem:{s}", .{member.user_id}));
                    const mcard = ui.div(c).column().wFull().p(8).gap(6).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
                    if (Moderation.person(c, sys, &self.avatars, member.user_id, design.personName(c, room.members, member.user_id), self.moderation.badgeOf(c, sys, member.user_id))) self.moderation.open(c, member.user_id);
                    if (crypto_ready) {
                        const act_row = ui.div(c).row().wFull().gap(6);
                        if (ui.button(c, sys.t("Verify"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                            self.verification.start(&self.worker, .{ .request_room_verification = .{ .user_id = member.user_id, .room_id = room.id } });
                            c.changed = true;
                        }
                        if (ui.button(c, sys.t("Devices"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                            self.readDevices(member.user_id, .ofRoom(room.id));
                            c.changed = true;
                        }
                        act_row.end();
                    }
                    if (self.inspected_devices) |insp| {
                        if (std.mem.eql(u8, insp.user_id, member.user_id)) {
                            self.inspected_box = mcard.id();
                            // Another height moves the rows after it, so another frame follows.
                            c.node(mcard.index).layout_dependent = true;
                            design.hLine(c, tk.outline_variant);
                            if (insp.devices.len == 0) {
                                ui.text(c, sys.t("No devices reported."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                            } else {
                                for (insp.devices) |dev| {
                                    ui.key(c, c.print("dev:{s}", .{dev.device_id}));
                                    const drow = ui.div(c).row().wFull().itemsCenter().justifyBetween().gap(6);
                                    ui.text(c, dev.name(), .{ .size = sys.size(.caption), .truncate = .ellipsis });
                                    Devices.trustChip(c, sys, dev.trust());
                                    drow.end();
                                    if (ui.button(c, if (dev.blocked) sys.t("Unblock") else sys.t("Block device"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                                        _ = self.submitFrom(.ofRoom(room.id), .{ .set_device_trust = .{ .user_id = member.user_id, .device_id = dev.device_id, .trust = if (dev.blocked) .unset else .blacklisted } });
                                        c.changed = true;
                                    }
                                    if (dev.failed) ui.text(c, sys.t("That did not work. Try again."), .{ .size = sys.size(.caption), .color = tk.warning, .wrap = true });
                                }
                                ui.text(c, sys.t("A blocked device gets no new message keys from you. It can still read what it already received."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
                            }
                        }
                    }
                    mcard.end();
                    if (ContextMenu.asked(c, mcard)) |at| self.moderation.person_menu.open(c, member.user_id, at);
                    if (LongList.hasFocus(c, mcard.index)) self.member_focus = Moderation.hashOf(member.user_id);
                }
                if (self.managed_id == null) self.moderation.others(c, sys);
                if (others.rows.heights.len == 0) {
                    ui.text(c, sys.t("Other room members are not listed here yet."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
                }
            }
        },
        .files => {
            self.handleMedia(c, sys, self.media.viewPanel(c, sys, self.media_reader.messages.items, self.olderMedia(), &self.image_cache, &self.playback, room.members, is_preview));
            self.renderTransferBar(c, io, sys, true);
        },
        .pinned => {
            ui.text(c, sys.t("Pinned messages"), .{ .size = sys.size(.caption), .weight = .semibold, .color = tk.on_surface_variant });
            if (is_preview) {
                const card = design.sectionCard(c, sys);
                ui.text(c, "Pinned in Zatrix design", .{ .size = sys.size(.label), .weight = .semibold });
                ui.text(c, "Compare Mono, Paper and Cobalt before the release.", .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
                card.end();
            } else if (room.pinned_event_ids.len == 0) {
                const card = design.sectionCard(c, sys);
                ui.text(c, sys.t("No pinned messages in this room."), .{ .size = sys.size(.label), .color = tk.on_surface_variant, .wrap = true });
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
                    const hdr = ui.div(c).row().wFull().itemsCenter().gap(2);
                    const author: ?Text = if (found) |msg| design.personName(c, room.members, msg.sender) else null;
                    if (author) |name| {
                        const face = ui.div(c).pr(6);
                        Avatars.mark(c, sys, found.?.sender, name, 24);
                        face.end();
                    }
                    const who = ui.div(c).column().grow().minW(0).gap(1);
                    ui.text(c, author orelse sys.t("Pinned message"), .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
                    if (found) |msg| ui.text(c, msg.time, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                    who.end();
                    if (design.iconButton(c, "pin-show", .go_to, false, sys, sys.t("Show message"))) {
                        self.side_page = false;
                        self.search.startJump(room.id, eid);
                        self.main_view = .timeline;
                        c.changed = true;
                    }
                    if (self.moderation.state()) |found_state| if (found_state.pin != .denied) {
                        if (design.iconButton(c, "pin-remove", .pin_off, false, sys, sys.t("Unpin"))) {
                            _ = self.worker.submit(.{ .pin_message = .{ .room_id = room.id, .event_id = eid, .pinned = false } });
                            c.changed = true;
                        }
                    };
                    hdr.end();
                    if (found) |msg|
                        MessageText.plainText(c, sys, msg.preview(c.alloc()), .{ .size = sys.size(.label), .color = sys.theme.text, .wrap = true })
                    else
                        ui.text(c, sys.t("This message is older than the loaded ones."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true });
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
    return !forwarding or room.tombstone == null and (!room.encrypted or ready);
}

/// Picks a room to open, or the one that gets the message to forward.
fn viewQuickSwitcher(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, rooms: []const Inbox.Room) void {
    const tk = sys.tokens;
    const forward = self.message_actions.forward;
    const ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(80).px(16).occlude();
    defer backdrop.end();
    const modal = ui.div(c).column().w(@min(500, c.size.w - 32)).rounded(sys.radius_md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().occlude();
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
    const title_height = @max(14, design.lineHeight(c, sys, .body, .medium));
    const counted_height = @max(title_height, design.badgeHeight(c, sys));
    var matches: std.ArrayList(*const Inbox.Room) = .empty;
    var heights: std.ArrayList(f32) = .empty;
    var index: ?usize = null;
    var focused: ?usize = null;
    for (rooms) |*room| if (switches(room.*, q, forward != null, ready)) {
        const hash = std.hash.Wyhash.hash(0, room.id);
        if (self.overlay_room == hash) index = matches.items.len;
        if (self.overlay_focus == hash) focused = matches.items.len;
        heights.append(c.alloc(), 16 + if (room.highlight_count > 0 or room.notification_count > 0) counted_height else title_height) catch break;
        matches.append(c.alloc(), room) catch break;
    };
    const count = matches.items.len;
    if (count > 0) if (design.takeListKey(c, false)) |key| {
        index = ((index orelse 0) + if (key == .up) count - 1 else 1) % count;
        moved = true;
    };
    const field = ui.textField(c, &self.overlay_query, .{ .placeholder = if (forward == null) sys.t("Go to a room…") else sys.t("Forward to a room…"), .width = .fill, .size = sys.size(.body) });
    self.trackEditId(self.overlay_query.last_id);
    if (design.iconButton(c, "qs-close", .close, false, sys, sys.t("Close (Escape)"))) {
        self.quick_switcher_open = false;
    }
    bar.end();
    if (forward) |f| if (f.encrypted) {
        const note = ui.div(c).wFull().px(12).pb(8);
        ui.text(c, sys.t("This message is encrypted. In a room without a lock, the server can read it."), .{ .size = sys.size(.caption), .color = tk.warning, .wrap = true });
        note.end();
    };
    design.hLine(c, tk.outline_variant);

    const list_height = 280;
    const list = ui.div(c).column().wFull().maxH(list_height).scrollY().p(6).gap(list_gap);
    // Layout keeps the offset within the list, which can be shorter than in the last frame.
    const from = @min(c.scroll.get(list.id()) orelse 0, @max(0, LongList.heightOf(heights.items, list_gap) - list_height));
    var shown: LongList = .{
        .heights = heights.items[0..count],
        .gap = list_gap,
        .from = from,
        .to = from + list_height,
        // Enter opens the first, and the arrows go on from it.
        .keep = &.{ index orelse 0, focused orelse 0 },
    };
    while (shown.next(c)) |at| {
        const room = matches.items[at].*;
        const current = at == index orelse 0;
        if (moved and current) self.overlay_room = std.hash.Wyhash.hash(0, room.id);
        ui.key(c, c.print("qs:{s}", .{room.id}));
        const row = ui.div(c).row().wFull().px(10).py(8).gap(8).itemsCenter().rounded(sys.radius).bg(if (current) tk.surface_highest else tk.surface_low).hover(tk.surface_high).control();
        if (moved and current) scrollIntoView(c, list, row);
        if (room.is_call) Rtc.RtcRoomBadge.icon(c, .call_room, 14, tk.on_surface_variant) else design.icon(c, if (room.encrypted) .lock else .tag, 14, if (room.encrypted) tk.lock else tk.on_surface_variant);
        ui.text(c, room.title, .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        ui.spacer(c);
        if (room.highlight_count > 0) {
            design.badge(c, sys, c.print("@ {d}", .{room.highlight_count}), tk.mention, tk.on_mention, null);
        } else if (room.notification_count > 0) {
            design.badge(c, sys, c.print("{d}", .{room.notification_count}), tk.surface_high, sys.theme.text, tk.outline_variant);
        } else if (room.marked_unread) design.unreadDot(c, sys);
        row.end();
        if (LongList.hasFocus(c, row.index)) self.overlay_focus = std.hash.Wyhash.hash(0, room.id);
        design.describeRoom(c, sys, row, room.encrypted, room.marked_unread, current, null, room.is_call);
        // Enter never sends a message to a room nobody named.
        if (c.interact(row.index, .{ .focusable = true }).clicked or (field.submitted and current and (forward == null or q.len > 0 or index != null))) {
            if (forward) |f| {
                if (self.echoes.send(io, &self.worker, room.id, .{ .body = f.body }))
                    self.setStagedNotice(sys.fmt(c, "Forwarded to {s}", .{room.title}))
                else
                    self.setStagedNotice(sys.t("Could not forward the message."));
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
        ui.text(c, sys.t("No matching rooms"), .{ .size = sys.size(.label), .color = tk.on_surface_variant });
    }
    list.end();
}

/// By where both were in the last frame.
fn scrollIntoView(c: *ui.Context, list: ui.Div, row: ui.Div) void {
    const id = list.id();
    const r = c.rects.get(row.id()) orelse return;
    const box = c.rects.get(id) orelse return;
    const scroll = c.scroll.get(id) orelse 0;
    if (r.y < box.y) ui.setScrollOffset(c, id, .y, @max(0, scroll - (box.y - r.y) - 6));
    if (r.y + r.h > box.y + box.h) ui.setScrollOffset(c, id, .y, scroll + (r.y + r.h - box.y - box.h) + 6);
}

fn viewCommandPalette(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, preset: *usize) void {
    const tk = sys.tokens;
    // What is behind cannot be reached with Tab.
    c.focusable_ids.clearRetainingCapacity();
    const backdrop = ui.div(c).fixed().sizeFull().bg(ui.Color.black.alpha(0.55)).layer(10).itemsCenter().pt(80).px(16).occlude();
    defer backdrop.end();
    const modal = ui.div(c).column().w(@min(500, c.size.w - 32)).rounded(sys.radius_md).bg(tk.surface_low).border(tk.outline_variant).borderW(1).clip().occlude();
    defer modal.end();

    const Cmd = struct { label: []const u8, hint: []const u8, id: usize, is_key: bool = false };
    const cmds = [_]Cmd{
        .{ .label = sys.t("Open settings"), .hint = sys.keys(","), .id = 0, .is_key = true },
        .{ .label = sys.t("Next theme"), .hint = sys.t("Theme"), .id = 1 },
        .{ .label = sys.t("Open rooms and Spaces"), .hint = sys.t("Spaces"), .id = 2 },
        .{ .label = sys.t("Media and files"), .hint = sys.t("Media"), .id = 3 },
        .{ .label = sys.t("Open connection status"), .hint = sys.t("Status"), .id = 4 },
        .{ .label = sys.t("Toggle side panel"), .hint = shortcuts.Action.side_panel.keys(sys.os), .id = 5, .is_key = true },
        .{ .label = sys.t("Open threads"), .hint = shortcuts.Action.threads.keys(sys.os), .id = 6, .is_key = true },
        .{ .label = sys.t("Clear room filters"), .hint = sys.t("Filter"), .id = 7 },
        .{ .label = sys.t("Search messages"), .hint = sys.t("All rooms"), .id = 8 },
        .{ .label = sys.t("Find in this room"), .hint = sys.keys("F"), .id = 11, .is_key = true },
        .{ .label = sys.t("Export chat…"), .hint = sys.t("File"), .id = 12 },
        .{ .label = sys.t("Create poll…"), .hint = sys.t("Room"), .id = 13 },
        .{ .label = sys.t("Share location…"), .hint = sys.t("Room"), .id = 14 },
        .{ .label = sys.t("New message"), .hint = shortcuts.Action.new_message.keys(sys.os), .id = 9, .is_key = true },
        .{ .label = sys.t("Notifications"), .hint = shortcuts.Action.notifications.keys(sys.os), .id = 10, .is_key = true },
        .{ .label = sys.t("Switch account"), .hint = sys.t("Accounts"), .id = 15 },
    };

    const q = c.print("{s}", .{std.mem.trim(u8, self.command_query.text(), " ")});
    var shown: std.ArrayList(Cmd) = .empty;
    for (cmds) |cmd| {
        if (cmd.id == 11 and self.selected == null) continue;
        if (cmd.id == 15 and self.accounts.entries.len == 0) continue;
        if ((cmd.id == 13 or cmd.id == 14) and !self.canPoll()) continue;
        if (cmd.id == 12 and (self.selected == null or !self.worker.loaded)) continue;
        if (q.len > 0 and std.ascii.findIgnoreCase(cmd.label, q) == null) continue;
        shown.append(c.alloc(), cmd) catch break;
    }
    const query_hash = std.hash.Wyhash.hash(0, q);
    if (query_hash != self.command_hash) self.command_index = 0;
    self.command_hash = query_hash;
    var moved = false;
    if (shown.items.len > 0) {
        self.command_index = @min(self.command_index, shown.items.len - 1);
        if (design.takeListKey(c, false)) |key| {
            self.command_index = (self.command_index + if (key == .up) shown.items.len - 1 else 1) % shown.items.len;
            moved = true;
        }
    }

    const bar = ui.div(c).row().wFull().px(12).py(8).itemsCenter().gap(8);
    design.icon(c, .search, 16, tk.on_surface_variant);
    const field = ui.textField(c, &self.command_query, .{ .placeholder = sys.t("Type a command…"), .width = .fill, .size = sys.size(.body) });
    self.trackEditId(self.command_query.last_id);
    if (design.iconButton(c, "cp-close", .close, false, sys, sys.t("Close (Escape)"))) {
        self.command_palette_open = false;
    }
    bar.end();
    design.hLine(c, tk.outline_variant);

    const list = ui.div(c).column().wFull().maxH(300).scrollY().p(6).gap(2);
    for (shown.items, 0..) |cmd, at| {
        const current = at == self.command_index;
        ui.key(c, c.print("cmd:{d}", .{cmd.id}));
        const row = ui.div(c).row().wFull().px(10).py(8).itemsCenter().justifyBetween().rounded(sys.radius).bg(if (current) tk.surface_highest else tk.surface_low).hover(tk.surface_high).control();
        if (moved and current) scrollIntoView(c, list, row);
        const label = ui.div(c).row().grow().minW(0);
        ui.text(c, cmd.label, .{ .size = sys.size(.body), .weight = .medium, .truncate = .ellipsis });
        label.end();
        if (cmd.is_key) design.kbdTag(c, sys, cmd.hint) else ui.text(c, cmd.hint, .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        row.end();
        ui.access.describe(c, row.index, .{ .role = .button, .label = c.print("{s}, {s}", .{ cmd.label, cmd.hint }), .selected = current });
        if (c.interact(row.index, .{ .focusable = true }).clicked or (field.submitted and current)) {
            self.command_palette_open = false;
            switch (cmd.id) {
                0 => self.openSettings(c, null),
                1 => design.cycleTheme(c, preset, &self.customization),
                2 => self.main_view = .space_overview,
                3 => self.openMedia(c),
                4 => self.openSettings(c, .connection),
                5 => {
                    self.main_view = .timeline;
                    if (self.sidePlace(c) != .closed) self.closeSide() else self.openSide(c, self.side_panel_tab);
                },
                6 => {
                    self.main_view = .timeline;
                    self.openSide(c, .threads);
                },
                7 => {
                    self.room_filter = .all;
                    self.query.set("");
                },
                8 => self.openSearch(c),
                9 => if (self.worker.ready) self.new_message.open(c, ""),
                10 => self.main_view = .notifications,
                11 => {
                    self.main_view = .timeline;
                    self.show_room = true;
                    self.openFind(c);
                },
                12 => self.openExport(c, io, self.selected.?),
                13 => self.polls.create(c, self.selected.?),
                14 => self.locations.create(c, self.selected.?, ""),
                15 => {
                    // Before the menu, which gives the keyboard back to where it was.
                    self.settleFocus(c);
                    self.accounts.open(c);
                },
                else => {},
            }
            c.changed = true;
        }
    }
    list.end();
}

/// Whether the user can send a poll or a place to the selected room.
fn canPoll(self: *Workspace) bool {
    const room = findRoom(self.worker.rooms.items, self.selected orelse return false) orelse return false;
    return self.worker.loaded and room.tombstone == null and (!room.encrypted or self.canEncrypt());
}

/// The viewer starts with what the message shows, so that is loaded first.
fn showPicture(self: *Workspace, c: *ui.Context, sys: design.System, content: matrix.media_events.MediaContent) void {
    var key_buf: [512]u8 = undefined;
    const preview = self.image_cache.preview(&key_buf, content, sys.chat.pictureBox(), c.scale) orelse return;
    if (self.image_cache.sizeOf(c, preview.key) != null) self.openPicture(c, content, preview.key) else self.requestPreview(c, sys, content);
}

/// Opens the dialog that a message was asked for.
fn openWanted(self: *Workspace, c: *ui.Context, sys: design.System) void {
    const wanted = self.message_actions.wants orelse return;
    self.message_actions.wants = null;
    defer gpa.free(wanted.event_id);
    const env = self.message_actions.env orelse return;
    const m = for (env.shown) |m| {
        if (std.mem.eql(u8, m.event_id orelse continue, wanted.event_id)) break m;
    } else return;
    switch (wanted.kind) {
        .source => self.source.open(&self.worker, env.room, m),
        .report => self.report.openMessage(c, env.room, m),
        .edit_poll => if (m.poll) |poll| self.polls.edit(c, env.room, wanted.event_id, poll),
        .end_poll => if (m.poll != null) self.polls.end(c, env.room, wanted.event_id),
        .update_share => self.locations.update(c, env.room, wanted.event_id),
        .stop_share => self.stopShare(env.room),
        .open_picture => if (m.media) |content| self.showPicture(c, sys, content),
        .save_media => if (m.media) |content| self.openSaveDialogAndSave(content.source, content.filename orelse content.body),
    }
    c.changed = true;
}

/// Reports the person whose card asked for it.
fn reportPerson(self: *Workspace, c: *ui.Context) void {
    const user_id = self.moderation.takeReport() orelse return;
    defer gpa.free(user_id);
    self.closeManaged(c);
    self.report.openUser(c, user_id);
}

/// A new recovery key is lost once its panel goes, so nothing in the app navigates away from it.
fn holdRecoveryKey(self: *Workspace, c: *ui.Context, io: std.Io) void {
    if (!self.setup.holdsKey()) return;
    self.picture_viewer.close(c);
    if (self.new_message.is_open) self.new_message.close(c);
    if (self.create.is_open) self.create.close(c);
    self.closeManaged(c);
    if (self.export_chat.isOpen()) self.export_chat.close(io);
    self.polls.close();
    self.locations.close();
    self.report.close();
    self.source.close();
    self.sign_out.scope = null;
    if (self.remove_devices.isOpen()) self.remove_devices.close();
    if (self.account_security.isOpen()) self.account_security.close();
    self.playback.shrink(c);
    if (self.settings.shows(.encryption) and !self.quick_switcher_open and !self.command_palette_open) return;
    self.openSettings(c, .encryption);
    c.frameIn(0);
}

fn viewPicture(self: *Workspace, c: *ui.Context, sys: design.System) void {
    self.fetchPosters(sys);
    if (self.playback.viewExpanded(c, sys)) {
        const playing = self.playback.playing.?;
        self.openSaveDialogAndSave(playing.source, playing.label);
    }
    const is_loading = if (self.picture_viewer.shown) |shown| self.hasActiveTransferForKey(shown.key) != null else false;
    switch (self.picture_viewer.view(c, sys, &self.image_cache, self.selected, is_loading)) {
        .none => return,
        .load => self.loadShown(),
        .save => if (self.picture_viewer.shown) |shown| self.openSaveDialogAndSave(shown.source, shown.label),
    }
    c.changed = true;
}

/// Whether there are rooms to look up a link in, also those of the last time while offline.
fn canFollow(self: *const Workspace) bool {
    return self.worker.ready or self.worker.offline and self.worker.loaded;
}

/// Goes where the waiting link leads. Nothing is joined or created here: a link can come from anyone,
/// so it only opens the dialog that asks.
fn followLink(self: *Workspace, c: *ui.Context, io: std.Io, me: Text, rooms: []const Inbox.Room, spaces: []const Inbox.Space) void {
    // An open dialog may have something that was typed.
    if (!self.canFollow() or self.hasDialog() or self.create.running != null) return;
    // It stays for `viewLink` if it is not valid.
    const link = DeepLink.parse(c.alloc(), self.link.get() orelse return) catch return;
    defer self.link.clear();
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    c.changed = true;
    switch (link.target) {
        .room => |id| {
            for (spaces) |space| if (isAt(space.room, id) or std.mem.eql(u8, space.id, id)) return self.showSpace(space.id);
            const room = for (rooms) |room| {
                if (isAt(room, id)) break room;
            } else return self.create.openLink(c, self.link.get().?, id);
            // It must be the open one before the jump looks for it.
            if (std.mem.eql(u8, self.selected orelse "", room.id)) self.goToRoom(room.id) else self.showRoom(c, io, room.id);
            if (link.event) |event| self.search.startJump(room.id, event);
        },
        .user => |id| {
            if (std.mem.eql(u8, id, me)) return self.openSettings(c, .account);
            if (NewMessage.existing(rooms, id)) |room| self.goToRoom(room.id) else self.new_message.open(c, id);
        },
    }
}

/// Goes where the notification leads that the user clicked, if they are still in the room.
fn openNotified(self: *Workspace, c: *ui.Context, io: std.Io, rooms: []const Inbox.Room) void {
    const target = self.notifications.target orelse return;
    // As for a link, it waits for a dialog.
    if (self.hasDialog() or self.create.running != null) return;
    defer self.notifications.forgetTarget();
    const is_invite = target == .room and self.findInvite(target.room) != null;
    if (target == .room and !is_invite and findRoom(rooms, target.room) == null) return;
    self.quick_switcher_open = false;
    self.command_palette_open = false;
    self.room_menu.close(c);
    self.create_menu.close(c);
    self.list_menu.close(c);
    self.picture_viewer.close(c);
    self.playback.shrink(c);
    self.moderation.select(null);
    c.changed = true;
    switch (target) {
        .page => self.main_view = .notifications,
        .room => |id| if (is_invite) self.showInvite(id) else if (std.mem.eql(u8, self.selected orelse "", id)) self.goToRoom(id) else self.showRoom(c, io, id),
    }
}

fn isAt(room: Inbox.Room, id: Text) bool {
    if (std.mem.eql(u8, room.id, id)) return true;
    for (room.aliases) |alias| if (std.mem.eql(u8, alias, id)) return true;
    return false;
}

/// A link that waits or is not valid, with a way to drop it. Also for the sign-in screen.
pub fn viewLink(self: *Workspace, c: *ui.Context, sys: design.System) void {
    const text = self.link.get() orelse return;
    const is_valid = if (DeepLink.parse(c.alloc(), text)) |_| true else |_| false;
    if (is_valid and self.canFollow()) return;
    const words = if (is_valid) sys.t("A Matrix link opens once your rooms are here.") else sys.t("This Matrix link is not valid.");
    if (!design.statusBanner(c, sys, .link, words, if (is_valid) sys.t("Cancel") else sys.t("Dismiss"), if (is_valid) .info else .warning)) return;
    self.link.clear();
    c.changed = true;
}

fn showRoom(self: *Workspace, c: *ui.Context, io: std.Io, id: Text) void {
    self.select(c, io, id);
    self.opened(id);
    self.show_room = true;
    self.main_view = .timeline;
    c.changed = true;
}

fn acceptInvite(self: *Workspace, room_id: Text) ?u64 {
    for (self.worker.rooms.invites) |invite| if (invite.is_direct and std.mem.eql(u8, invite.room_id, room_id)) {
        if (invite.inviter) |user_id| return self.worker.submit(.{ .join_direct = .{ .room_id = room_id, .user_id = user_id } });
    };
    return self.worker.joinRoom(.{ .room = room_id });
}

fn answerInvite(self: *Workspace, c: *ui.Context, choice: Invites.Choice) void {
    self.invites.answered(choice, if (choice.accept) self.acceptInvite(choice.room_id) else self.worker.leaveRoom(choice.room_id));
    c.changed = true;
}

fn handleInvite(self: *Workspace, c: *ui.Context, event: Invites.Event) void {
    switch (event) {
        .answer => |choice| self.answerInvite(c, choice),
        .show => |id| self.showInvite(id),
    }
    c.changed = true;
}

/// Goes to the chat with the user, or accepts their invite to one. False if there is neither.
fn openDirect(self: *Workspace, c: *ui.Context, user_id: Text) bool {
    if (NewMessage.existing(self.worker.rooms.items, user_id)) |room| {
        self.queueSelect(room.id);
        self.show_room = true;
        self.main_view = .timeline;
        c.changed = true;
        return true;
    }
    for (self.worker.rooms.invites) |invite| {
        if (!invite.is_direct or !std.mem.eql(u8, invite.inviter orelse "", user_id)) continue;
        self.invites.answered(.{ .room_id = invite.room_id, .accept = true }, self.acceptInvite(invite.room_id));
        return true;
    }
    return false;
}

fn canEncrypt(self: *Workspace) bool {
    return Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
}

/// A direct chat tells how the other person is under its name.
fn headerTitle(c: *ui.Context, sys: design.System, title: Text, presence: ?Inbox.Presence.Entry) void {
    const column = if (presence != null) ui.div(c).column().grow().minW(0) else null;
    ui.text(c, title, .{ .weight = .semibold, .size = sys.size(.message), .truncate = .ellipsis });
    if (presence) |entry| Presence.line(c, sys, entry, .caption);
    if (column) |box| box.end();
}

fn viewUserCard(self: *Workspace, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, here: ?Inbox.Room, me: Text) void {
    const asked = self.moderation.card(c, sys, rooms, here, me) orelse return;
    self.setPriority(c, asked.room_id, findRoom(rooms, asked.room_id), .favourite, asked.on);
}

/// Writes to the person whose card asked for it.
fn messagePerson(self: *Workspace, c: *ui.Context) void {
    const user_id = self.moderation.takeMessage() orelse return;
    defer gpa.free(user_id);
    self.closeManaged(c);
    // The dialog says that a chat would not be encrypted.
    if (!self.openDirect(c, user_id)) if (self.canEncrypt()) self.new_message.start(&self.worker, user_id, true) else self.new_message.open(c, user_id);
}

fn peopleEnv(self: *Workspace, io: std.Io, me: Text) PeopleSearch.Env {
    return .{ .io = io, .worker = &self.worker, .avatars = &self.avatars, .me = me, .rooms = self.worker.rooms.items };
}

fn viewNewMessage(self: *Workspace, c: *ui.Context, sys: design.System, io: std.Io, me: Text) void {
    const can_encrypt = self.canEncrypt();
    const user_id = self.new_message.view(c, sys, .{
        .people = self.peopleEnv(io, me),
        .can_encrypt = can_encrypt,
    }) orelse return;
    if (self.openDirect(c, user_id)) self.new_message.close(c) else self.new_message.start(&self.worker, user_id, can_encrypt);
    c.changed = true;
}

/// The same rules as for pictures.
fn fetchPosters(self: *Workspace, sys: design.System) void {
    for (self.playback.missing.items) |video| {
        var buffer: [256]u8 = undefined;
        const key = Playback.posterKey(&buffer, video.content) orelse continue;
        const info = video.content.info.?;
        const label = video.content.filename orelse video.content.body;
        if (!video.in_view) self.forgetFetched(key) else if (sys.chat.auto_pictures and self.hasActiveTransferForKey(key) == null) {
            if (Playback.thumbnailOf(video.content)) |source| {
                const thumbnail = info.thumbnail_info orelse matrix.media_events.ThumbnailInfo{};
                self.autoFetch(source, thumbnail.mimetype, thumbnail.size, .{ .key = key }, label, ImageCache.max_entry_bytes);
            } else self.autoFetch(video.content.source, info.mimetype, info.size, .{ .key = key }, label, Playback.max_cover_bytes);
        }
    }
}

/// A picture that was here once may be fetched again when it is back in view.
fn forgetFetched(self: *Workspace, cache_key: Text) void {
    const hash = std.hash.Wyhash.hash(0, cache_key);
    if (self.auto_fetched.get(hash) orelse false) _ = self.auto_fetched.remove(hash);
    _ = self.auto_fetched.remove(std.hash.Wyhash.hash(1, cache_key));
}

/// Runs after the frame was built, so that it sees where its clicks led.
fn settleSetup(self: *Workspace, c: *ui.Context, io: std.Io) void {
    self.holdRecoveryKey(c, io);
    if (self.setup.visible and !self.settings.shows(.encryption)) self.setup.leave(c);
}

fn retryCrypto(self: *Workspace, c: *ui.Context) void {
    self.worker.retry();
    c.changed = true;
}

fn viewSignOut(self: *Workspace, c: *ui.Context, sys: design.System, session: *const @import("matrix").auth.Session) Action {
    const scope = self.sign_out.scope.?;
    switch (self.sign_out.view(c, sys, .{
        .status = self.worker.crypto.getStatus(),
        .is_offline = self.worker.offline,
        .setup = &self.setup,
        .devices = self.own_devices.checked(),
        .device_id = session.device_id orelse "",
    })) {
        .none => {},
        .sign_out => return if (scope == .device) .local_sign_out else .sign_out,
        .back_up => {
            self.setup.backUp(&self.worker);
            self.openSettings(c, .encryption);
        },
        .set_up_backup => self.openSettings(c, .encryption),
    }
    return .none;
}

fn viewSettings(
    self: *Workspace,
    c: *ui.Context,
    io: std.Io,
    system: design.System,
    session: ?*const @import("matrix").auth.Session,
    preset: *usize,
    rooms: []const Inbox.Room,
    user_id: Text,
    now_ms: i64,
) Action {
    for ([_]*const ui.TextBuffer{ &self.settings.query, &self.settings.theme_input, &self.settings.picker.text, &self.moderation.picker.text, &self.settings.devices.new_name, &self.presence.message }) |buffer| self.trackEditId(buffer.last_id);
    for (self.settings.feedback.buffers()) |buffer| self.trackEditId(buffer.last_id);
    self.settings.system_notifications = if (self.notifications.adapter.isAlwaysUnavailable()) .unavailable else if (self.notifications.failed) .failing else .available;
    // Says whether there is a dictionary.
    if (self.settings.tab == .chat) self.spelling.prepare(c);
    self.settings.system_spelling = self.spelling.status();
    switch (self.settings.view(c, system, preset, &self.customization, user_id, session == null, .{
        .status = self.worker.crypto.getStatus(),
        .setup = if (session != null) &self.setup else null,
        .verification = if (session != null) &self.verification else null,
        .worker = &self.worker,
        .profile = if (session != null) &self.profile else null,
        .packs = if (session != null) &self.pack_editor else null,
        .io = io,
        .avatars = &self.avatars,
        .calls = if (session != null) &self.calls else null,
        .presence = if (session != null) &self.presence else null,
        .contacts = if (session != null) &self.contacts else null,
        .notice = self.noticeAt(.settings),
        .notice_failed = if (self.action_notice) |notice| notice.kind == .failed else false,
        .rooms = rooms,
        .devices = self.own_devices.devices(),
        .device_id = if (session) |s| s.device_id orelse "" else "",
        .management = self.own_devices.management(),
        // Without the identity there are no keys to give.
        .can_link = self.worker.crypto.getStatus() == .ready and (self.setup.holds_identity orelse false) and self.own_devices.canLink(),
        .devices_failure = self.own_devices.failure,
        .now_ms = now_ms,
        .connection = .{
            .offline = self.worker.isConnectionLost(),
            .storage_failed = self.worker.storage_failed,
            .syncing = self.worker.isBusy(),
            .ready = self.worker.ready,
            .reader_failed = self.reader.failed,
            .loading_older = self.reader.loading_older or self.backfill_action_id != null,
            .room_count = rooms.len,
            .is_preview = session == null,
            .messages = if (session != null) self.reader.messages.items else &.{},
            .room_title = for (rooms) |room| {
                if (std.mem.eql(u8, room.id, self.selected orelse "")) break room.title;
            } else null,
            .crypto_status = self.worker.crypto.getStatus(),
            .outbox_failure = self.worker.outbox_failure,
        },
    })) {
        .account => |asked| {
            switch (asked) {
                .none => {},
                .change_password => self.account_security.open(.password),
                .deactivate => self.account_security.open(.deactivation),
                .retry => self.own_devices.wants_account = true,
                .contact => |contact| switch (contact) {
                    .none => {},
                    .add_email => self.account_security.open(.email),
                    .add_phone => self.account_security.open(.phone),
                    .remove => |entry| self.account_security.openRemoval(entry.medium, entry.address),
                },
                .open_page, .open_deactivation_page => {
                    const url = self.own_devices.accountUrl(c.alloc(), if (asked == .open_page) null else "org.matrix.account_deactivate", null);
                    if (url == null or !MessageText.open_url(url.?)) self.setNotice(.settings, .failed, "The browser could not be opened.");
                },
            }
            c.changed = true;
        },
        .devices => |asked| switch (asked) {
            .none => {},
            .refresh => {
                self.own_devices.keys_at = null;
                self.own_devices.wanted = true;
                c.changed = true;
            },
            .rename => |name| {
                self.settings.devices.renaming = self.worker.submit(.{ .rename_device = .{ .device_id = name.device_id, .name = name.name } });
                if (self.settings.devices.renaming == null) self.settings.devices.rename_failure = .storage;
                c.changed = true;
            },
            .remove => |ids| {
                self.remove_devices.open(self.own_devices.devices() orelse &.{}, ids);
                c.changed = true;
            },
            .open_page => |id| {
                const url = self.own_devices.pageUrl(c.alloc(), id);
                if (url == null or !MessageText.open_url(url.?)) self.setNotice(.settings, .failed, system.t("The browser could not be opened."));
                c.changed = true;
            },
            .retry_crypto => self.retryCrypto(c),
            .verify_this => self.verification.start(&self.worker, .{ .request_verification = .{ .user_id = user_id } }),
            .verify => |id| self.verification.start(&self.worker, .{ .request_verification = .{ .user_id = user_id, .device_id = id } }),
            .set_blocked => |b| _ = self.submitFrom(.settings, .{ .set_device_trust = .{ .user_id = user_id, .device_id = b.device_id, .trust = if (b.blocked) .blacklisted else .unset } }),
            .open_encryption => self.openSettings(c, .encryption),
            .link => {
                self.link_device.is_open = true;
                c.changed = true;
            },
            .sign_out => self.askSignOut(c, .account),
        },
        .close => self.closeSettings(c),
        // The preview has nothing to lose.
        .sign_out => if (session == null) return .sign_out else self.askSignOut(c, .account),
        .retry_connection => {
            self.worker.retry();
            self.reader.dirty = true;
            c.changed = true;
        },
        .retry_crypto => self.retryCrypto(c),
        .set_room_notifications => |rn| {
            self.setNotifyMode(rn.room_id, rn.mode, .settings);
            c.changed = true;
        },
        .unignore => |user| {
            if (self.submitFrom(.settings, .{ .set_ignored_user = .{ .user_id = user, .ignored = false } }) == null) self.setNotice(.settings, .failed, system.t("Could not send the request."));
            c.changed = true;
        },
        .none => {},
    }
    return .none;
}

pub fn view(
    self: *Workspace,
    c: *ui.Context,
    look: design.System,
    io: std.Io,
    root: Text,
    session: ?*const @import("matrix").auth.Session,
    preset: *usize,
) Action {
    var system = look;
    if (session != null) {
        system.matrix_links = &self.link;
        system.pictures = &self.avatars;
    }
    system.math = &self.math;
    self.math.update(c, .{ look.theme.text, look.tokens.on_surface_variant });
    system.spelling = &self.spelling;
    // Borrows the frame's room and messages, so it never outlives the frame.
    system.now_ms = wallMs(io);
    self.system = system;
    self.message_actions.env = null;
    self.shown_messages = &.{};
    self.handleShortcuts(c);
    self.spelling.update(c, io, self.settings.spellcheck, self.settings.language);
    self.holdRecoveryKey(c, io);
    self.settleFocus(c);
    defer if (session != null) self.planPoll(c, io);
    if (session) |signed_in| {
        self.setup.poll(&self.worker, signed_in.user_id);
        self.link_device.poll(io, &self.worker);
        self.verification.poll(&self.worker);
    }
    // Closed in any way, the room picker forgets the message.
    if (!self.quick_switcher_open) {
        self.message_actions.endForward();
        self.overlay_room = null;
    }
    // Whichever composer shows suggestions says so again.
    self.message_actions.mentions.open = false;
    self.slash.open = false;
    // Apply deferred room selection between build passes so the previous room's state is never
    // rendered against a freshly cleared reader in the same frame.
    if (self.pending_select) |next_id| {
        self.pending_select = null;
        defer gpa.free(next_id);
        const open_call = self.pending_call_view;
        self.pending_call_view = false;
        self.select(c, io, next_id);
        if (open_call and std.mem.eql(u8, self.selected orelse "", next_id)) self.showCall(true);
        self.opened(next_id);
    }
    self.are_members_drawn = false;
    self.dock_status = null;
    self.settleNotice(c);
    const compact = c.size.w < design.space.compact_breakpoint;
    if (compact and !self.show_room) self.side_page = false;
    if (!compact and self.side_page) {
        self.side_page = false;
        self.side_panel_open = true;
    }
    if (self.main_view != .timeline or compact and !self.show_room) self.marked_here = false;
    // The window grew: the media screen is only for narrow ones.
    if (c.size.w >= media_panel_min_w and self.main_view == .media_files) self.openMedia(c);
    const rooms = if (session == null) &sample_rooms else self.echoes.rooms(c.alloc(), self.worker.rooms.items, self.worker.syncs);
    const user_id: Text = if (session) |s| s.user_id else "@alex:example.org";
    const spaces: []const Inbox.Space = if (session == null) &sample_spaces else self.echoes.spaces(c.alloc(), self.worker.rooms.spaces, self.worker.syncs);
    if (session != null) self.echoes.forgetGone(self.worker.rooms.items, self.worker.rooms.spaces);
    // The Space was left, or its sync is not there anymore.
    if (self.space_id != null and findSpace(spaces, self.space_id) == null) self.selectSpace(null);
    const space = findSpace(spaces, self.space_id);
    if (self.invites.settle(self.worker.rooms.invites, self.worker.rooms.items, self.worker.rooms.spaces)) |id| {
        defer gpa.free(id);
        if (findSpace(self.worker.rooms.spaces, id) != null) self.showSpace(id) else self.showRoom(c, io, id);
        c.changed = true;
    }
    // Answered here or on another device.
    if (self.main_view == .invite and self.findInvite(self.invite_open) == null) self.main_view = .timeline;
    if (self.new_message.arrived(self.worker.rooms.items)) |id| {
        defer gpa.free(id);
        self.new_message.close(c);
        self.showRoom(c, io, id);
    }
    if (self.create.arrived(self.worker.rooms.items, self.worker.rooms.spaces)) |made| {
        defer gpa.free(made.id);
        self.create.close(c);
        if (made.is_space) self.showSpace(made.id) else self.showRoom(c, io, made.id);
        c.changed = true;
    }
    if (self.moderation.replacement) |id| {
        self.moderation.replacement = null;
        defer gpa.free(id);
        self.closeManaged(c);
        self.awaitRoom(id);
    }
    if (session) |s| {
        self.followLink(c, io, s.user_id, rooms, spaces);
        self.openNotified(c, io, rooms);
    }
    if (self.awaited) |id| if (findRoom(rooms, id) != null) {
        self.awaited = null;
        defer gpa.free(id);
        self.showRoom(c, io, id);
    };
    if (!self.hasDialog() and !self.quick_switcher_open and !self.command_palette_open and self.main_view != .search) self.stepRoom(c, rooms, spaces, space);
    const active: ?Inbox.Room = for (rooms) |room| {
        if (std.mem.eql(u8, self.selected orelse "", room.id)) break room;
    } else if (rooms.len > 0) rooms[0] else null;
    if (active) |room| {
        if (!std.mem.eql(u8, self.selected orelse "", room.id)) self.select(c, io, room.id);
    } else if (self.selected != null) self.select(c, io, null);
    if (active) |room| if (self.main_view == .timeline and (!compact or self.show_room)) {
        self.noteRecent(room.id);
        if (space) |s| self.rememberRoom(s, room.id);
    };
    if (session != null) {
        self.settleVoice(c, rooms, if (active) |room| room.id else null);
        if (active) |room| self.settleAttachment(c, room);
    }
    const call_room: ?Inbox.Room = if (active) |room| if (session != null and self.showsCall(room, compact)) room else null else null;
    if (session) |s| {
        self.settleRtc(c, io, s, call_room);
        self.settleCall(c, io, user_id, c.input.window_active);
    }
    self.image_cache.poll();
    self.playback.posters = &self.image_cache;
    if (session != null) self.playback.begin(c, io, &self.worker);
    self.avatars.worker = if (session != null) &self.worker else null;
    self.avatars.load = system.chat.auto_pictures;
    self.avatars.room = null;
    self.link_previews.worker = self.avatars.worker;
    self.link_previews.enabled = self.settings.show_link_previews;
    self.link_previews.encrypted = self.settings.encrypted_link_previews;
    self.link_previews.load_pictures = system.chat.auto_pictures;
    for (self.worker.rooms.items) |*room| if (std.mem.eql(u8, room.id, self.selected orelse "")) {
        self.avatars.room = &room.avatars;
    };
    if (!self.settings.is_open and self.profile_card.at == null) self.profile.asked = false;
    if (session != null) {
        self.readOwnDevices(user_id);
        const open_chat = if (findRoom(rooms, self.selected orelse "")) |room| Presence.partner(room) else null;
        self.presence.poll(&self.worker, user_id, &.{ open_chat, self.moderation.member });
    }
    self.trackEditId(self.pack_editor.name.last_id);
    self.moderation.env = null;
    const managed = if (session != null) self.findManaged() else null;
    // It was left meanwhile.
    if (managed == null) self.closeManaged(c);
    const inviting = if (session != null and self.invite.room != null) self.findPlace(self.invite.room.?) else null;
    if (inviting == null and self.invite.room != null) self.invite.close(c);
    if (session != null) if (if (managed orelse inviting) |m| m.room.id else self.selected) |id| {
        const hash = std.hash.Wyhash.hash(0, id);
        if (self.managed != hash) self.moderation.roomChanged();
        self.managed = hash;
        if (self.manage_tab) |tab| self.moderation.full_tab = tab;
        self.manage_tab = null;
        var parents: std.ArrayList(Text) = .empty;
        for (spaces) |s| if (s.lists(id)) parents.append(c.alloc(), s.id) catch {};
        self.moderation.env = .{
            .io = io,
            .worker = &self.worker,
            .room = id,
            .generation = self.session_generation,
            .seen_edit_ids = &self.seen_edit_ids,
            .avatars = &self.avatars,
            .packs = &self.pack_editor,
            .parents = parents.items,
            .is_space = if (managed orelse inviting) |m| m.is_space else false,
        };
        self.moderation.focus(&self.worker, id);
        if (self.pending_person) |pending| if (std.mem.eql(u8, id, pending.room)) {
            self.pending_person = null;
            defer {
                gpa.free(pending.room);
                gpa.free(pending.user);
            }
            switch (pending.action) {
                .profile => self.moderation.open(c, pending.user),
                .kick => {
                    self.moderation.open(c, pending.user);
                    self.moderation.confirm = .kick;
                },
                .ban => {
                    self.moderation.open(c, pending.user);
                    self.moderation.confirm = .ban;
                },
                .mention => {
                    if (self.findPlace(id)) |place| if (place.room.is_call) self.showCall(false);
                    self.message_actions.setInsert(.room, c.print("{s} ", .{pending.user}));
                },
            }
            c.changed = true;
        };
    } else if (self.moderation.person_menu.room) |menu_room| {
        self.moderation.focus(&self.worker, menu_room);
    };
    system.people = if (session == null) .{ .members = &sample_people, .me = user_id } else if (active) |room| self.peopleIn(c.alloc(), room, user_id) else .{};
    self.system = system;
    self.threads.now = &.{};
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
        self.reader.wake = self.worker.wake;
        self.reader.crypto = &self.worker.crypto;
        self.reader.ignored = self.worker.rooms.ignored;
        const open_room = findRoom(self.worker.rooms.items, id);
        self.reader.moderators = if (open_room) |room| room.moderators else &.{};
        self.reader.shares = if (open_room) |room| room.shares else &.{};
        self.reader.poll(io, root, s, id, self.worker.offline);
        if (self.showsMedia()) {
            self.media_reader.wake = self.worker.wake;
            self.media_reader.filter = .media;
            self.media_reader.crypto = &self.worker.crypto;
            self.media_reader.ignored = self.worker.rooms.ignored;
            self.media_reader.poll(io, root, s, id, self.worker.offline);
        }
        self.playback.check(self.reader.messages.items, self.media_reader.messages.items, self.media_reader.has_older);
    };

    const visible: ?Text = if (self.main_view == .timeline and !self.hasDialog() and c.input.window_active and !self.side_page and (!compact or self.show_room)) blk: {
        const id = self.selected orelse break :blk null;
        const rs = self.room_states.getPtr(id) orelse break :blk null;
        if (call_room != null) break :blk null;
        break :blk if (rs.following) id else null;
    } else null;
    self.notifications.receive(&self.worker.notices, &self.settings, visible);
    self.pumpNotifications(c, io);
    if (visible) |id| for (self.worker.rooms.items) |room| if (std.mem.eql(u8, room.id, id)) {
        if (self.echoes.markRead(room)) c.frameIn(0);
    };
    self.countUnread(rooms);
    const total_mentions = self.counts.mentions;

    // Persistent status alert banners
    if (self.worker.storage_failed or self.worker.isConnectionLost()) {
        const msg = if (self.worker.storage_failed) self.t("The local storage cannot be opened") else self.t("Offline. Rooms show what is stored on this device.");
        if (design.statusBanner(c, system, if (self.worker.storage_failed) .warning else .wifi_off, msg, self.t("Retry"), .danger)) {
            self.worker.retry();
            self.reader.dirty = true;
            c.changed = true;
        }
    }
    if (session != null) self.viewLink(c, system);
    self.accounts.banner(c, system);
    if (self.worker.save_warning) {
        _ = design.statusBanner(c, system, .warning, system.tr(session_mod.save_warning_message), null, .warning);
    }

    if (session != null and !(self.settings.is_open and self.settings.tab == .encryption) and self.setup.banner(c, system)) self.openSettings(c, .encryption);
    // The settings have it too, as nothing under a dialog can be clicked.
    if (session != null and !self.hasDialog()) self.verification.banner(c, system, .{ .worker = &self.worker, .devices = self.own_devices.checked() });

    const call_area = self.callArea(c, compact);
    const has_picture = CallOverlay.fits(c, &self.calls, call_area);
    const has_sidebar = self.showsSidebar(c, active);
    if (self.calls.isShown() and !self.calls.is_full and !has_picture and !has_sidebar) CallOverlay.bar(c, system, &self.calls);

    // Explicit keys on body and chat keep timeline scroll IDs stable across compact toggles and banners.
    ui.key(c, "ws-body");
    const body = ui.div(c).row().wFull().grow();
    self.viewPages(c, io, system, session, preset, .{
        .rooms = rooms,
        .spaces = spaces,
        .space = space,
        .active = active,
        .user_id = user_id,
        .mentions = total_mentions,
        .has_call_picture = has_picture,
    });
    body.end();

    // Over the pages, the last one on top.
    if (self.calls.isShown() and !self.calls.is_full and has_picture) self.call_overlay.view(c, system, &self.calls, call_area.?);
    if (!has_sidebar) if (self.rtc) |*host| {
        const top = if (call_area) |area| area.y else 48;
        if (host.viewBar(c, system, if (call_room) |room| room.id else null, top, wallMs(io))) |id| {
            self.returnToCall(id);
            c.changed = true;
        }
    };
    const over: u32 = @intCast(c.nodes.items.len);
    if (self.calls.isShown() and self.calls.is_full) self.call_view.view(c, system, &self.calls, &self.settings.calls) else self.call_view.devices_at = null;
    if (self.main_view == .timeline and !self.isModal()) self.message_actions.floating(c, system);
    if (self.message_actions.wants_packs) |wanted| {
        self.message_actions.wants_packs = null;
        self.pack_editor.tab = if (wanted == .stickers) .stickers else .emojis;
        self.openSettings(c, .packs);
    }
    // The timeline, the thread panel and the menu all can ask for it.
    if (self.message_actions.forward != null and !self.quick_switcher_open) self.openQuickSwitcher(c);
    if (session) |s| {
        if (self.main_view == .timeline and !self.quick_switcher_open and !self.command_palette_open and !self.hasDialog())
            self.viewUserCard(c, system, rooms, active, s.user_id);
        self.viewRoomMenu(c, io, system, s.user_id);
    }
    self.viewCreateMenu(c, system, spaces, space, session != null);
    self.viewListMenu(c, system, rooms, space, session != null);
    self.viewMoreMenu(c, io, system);
    self.viewProfileCard(c, system, user_id, session != null);
    if (self.isModal()) self.accounts.close(c) else self.accounts.view(c, system);
    if (session != null) {
        self.messagePerson(c);
        self.reportPerson(c);
        self.openWanted(c, system);
    }
    if (self.quick_switcher_open) self.viewQuickSwitcher(c, io, system, rooms);
    if (self.command_palette_open) self.viewCommandPalette(c, io, system, preset);
    self.settleFocus(c);
    var action: Action = .none;
    // One at a time, and the settings wait below.
    if (self.sign_out.scope != null and session != null) {
        action = self.viewSignOut(c, system, session.?);
    } else if (self.remove_devices.isOpen() and session != null) {
        self.remove_devices.view(c, system, .{ .worker = &self.worker, .user_id = user_id });
    } else if (self.account_security.isOpen() and session != null) {
        self.account_security.view(c, system, .{ .io = io, .worker = &self.worker, .user_id = user_id });
        for (self.account_security.buffers()) |buffer| self.trackEditId(buffer.last_id);
    } else if (self.verification.is_open and session != null) {
        self.verification.view(c, system, io, .{ .worker = &self.worker, .devices = self.own_devices.checked() });
        self.trackEditId(self.verification.entry.text.last_id);
    } else if (self.link_device.is_open and session != null) {
        self.link_device.view(c, system, io, session.?);
        for ([_]u64{ self.link_device.login.digits.last_id, self.link_device.login.entry.text.last_id }) |id| self.trackEditId(id);
    } else if (self.new_message.is_open and session != null) {
        self.viewNewMessage(c, system, io, user_id);
    } else if (inviting != null and self.invite.room != null) {
        self.invite.view(c, system, .{ .people = self.peopleEnv(io, user_id), .here = inviting.?.room.*, .rights = self.moderation.state() });
        self.trackEditId(self.invite.search.query.last_id);
    } else if (self.source.is_open and session != null) {
        self.source.view(c, system);
    } else if (self.report.user_id != null and session != null) {
        self.report.view(c, system, &self.worker);
        self.trackEditId(self.report.reason.last_id);
    } else if (self.polls.open != null and session != null) {
        self.polls.view(c, system, .{ .io = io, .worker = &self.worker, .messages = self.reader.messages.items });
        for (self.polls.buffers()) |buffer| self.trackEditId(buffer.last_id);
    } else if (self.locations.open != null and session != null) {
        self.locations.view(c, system, .{ .io = io, .worker = &self.worker });
        for (self.locations.buffers()) |buffer| self.trackEditId(buffer.last_id);
    } else if (self.sections.isOpen() and session != null) {
        self.viewSectionDialog(c, io, system, rooms);
    } else if (self.create.is_open) {
        self.create.view(c, system, .{ .worker = &self.worker, .rooms = rooms, .spaces = spaces, .me = user_id, .is_live = session != null });
    } else if (self.export_chat.isOpen() and session != null) {
        const id = self.export_chat.room.?;
        const loaded: ?usize = if (std.mem.eql(u8, id, self.selected orelse "")) self.reader.limit else null;
        self.export_chat.view(c, system, .{ .io = io, .root = root, .session = session.?, .worker = &self.worker, .rooms = rooms, .loaded = loaded });
    } else if (self.settings.is_open) {
        action = self.viewSettings(c, io, system, session, preset, rooms, user_id, std.Io.Clock.real.now(io).toMilliseconds());
    } else if (managed != null and self.managed_id != null) {
        const m = managed.?;
        // Its members, not those of the room behind.
        self.avatars.room = &m.room.avatars;
        if (self.moderation.view(c, system, m.room.*, user_id)) self.closeManaged(c) else if (!self.moderation.accessDialog(c, system) and !self.moderation.roleInfoDialog(c, system)) self.viewUserCard(c, system, rooms, m.room.*, user_id);
    } else if (session != null) {
        _ = self.moderation.accessDialog(c, system);
    }
    self.viewPicture(c, system);
    if (session != null) self.viewPersonMenu(c, system, user_id);
    // What is under it is not for screen readers either.
    if (c.nodes.items.len > over) {
        var under = c.node(c.node(body.index).parent).first_child;
        while (under < over) : (under = c.node(under).next) ui.access.hide(c, under);
    }
    if (session != null) {
        const joined: ?Text = if (self.rtc) |*host| if (host.session.isActive()) host.session.room.?.name else null else null;
        const elsewhere: ?Text = if (self.calls.is_elsewhere) if (self.accounts.call) |call| call.user_id else "" else null;
        CallBanner.view(c, system, &self.calls, &self.avatars, joined orelse elsewhere);
    }
    self.settleSetup(c, io);
    return action;
}

/// Lets the call go on, and keeps apart what cannot run beside it. `is_seen` says whether the user looks
/// at this account.
fn settleCall(self: *Workspace, c: *ui.Context, io: std.Io, me: Text, is_seen: bool) void {
    const calls = &self.calls;
    calls.begin(c, io, &self.worker, me, self.settings.calls);
    // A lobby alone hears and plays nothing.
    const is_busy = calls.is_elsewhere or calls.call.isLive() and !calls.call.isRinging() or self.rtc != null and self.rtc.?.session.isActive();
    self.voices.is_blocked = is_busy;
    self.playback.is_blocked = is_busy;
    if (is_busy) {
        self.voices.finish();
        self.playback.stop();
    }
    if (self.playback.was_refused) {
        self.playback.was_refused = false;
        self.setStagedNotice(self.tr(not_in_call));
    }
    // Only while the user looks at it.
    if (calls.is_previewing and !self.settings.shows(.calls)) calls.setPreview(false);
    if (!calls.call.isRinging()) return self.notifications.stopRinging();
    if (self.rung == calls.call.session or is_seen or calls.ringtone.is_silenced) return;
    self.rung = calls.call.session;
    self.notifications.ring(&self.settings, .{
        .room_id = calls.call.room_id,
        .room = calls.title(),
        .caller = calls.call.peer,
        .is_video = calls.call.video,
        .sound = calls.ringtone.isAudible() and self.settings.notification_sounds,
    });
}

/// The clock of the call rooms, whose events have times of servers.
fn wallMs(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
}

/// Whether the call of a room is on the screen, or would be under a dialog.
fn showsCall(self: *const Workspace, room: Inbox.Room, compact: bool) bool {
    return (if (room.is_call) !self.show_messages else self.show_call) and self.main_view == .timeline and (!compact or self.show_room);
}

/// Shows the call of the open room, or its messages.
fn showCall(self: *Workspace, on: bool) void {
    self.show_call = on;
    self.show_messages = !on;
}

/// The session knows more about its own call than the last sync does.
fn callSummary(self: *const Workspace, room: Inbox.Room) ?Rtc.RtcSummary {
    const host = if (self.rtc) |*host| host else return room.rtc;
    return if (host.session.isActive() and host.session.isIn(room.id)) host.session.roster.summary() else room.rtc;
}

fn rtcRoom(room: Inbox.Room) Rtc.RtcSession.Room {
    const state: Rtc.CallState = room.call orelse .{};
    return .{
        .id = room.id,
        .name = room.title,
        // What the room is comes from its first event. Without that nothing about it is certain.
        .encryption = if (room.encrypted) .encrypted else if (room.call != null) .none else .unknown,
        .can_take_part = state.can_take_part,
        .slot = state.slot,
    };
}

/// Lets the call of a room go on, or its lobby end. `shown` is the call room on the screen. Before
/// `settleCall`, as only one of the two may read what the engine says.
fn settleRtc(self: *Workspace, c: *ui.Context, io: std.Io, session: *const matrix.auth.Session, shown: ?Inbox.Room) void {
    const now = wallMs(io);
    if (self.worker.expireCalls(now)) |at| c.frameIn(@max(1, @as(f32, @floatFromInt(at -| now)) / 1000));
    if (self.rtc == null) self.rtc = .init(gpa, io, null, session.user_id, session.device_id orelse return);
    const host = &self.rtc.?;
    if (self.rtc_rooms != self.worker.room_changes) {
        self.rtc_rooms = self.worker.room_changes;
        if (host.session.machine.state != .idle) {
            const room = findRoom(self.worker.rooms.items, host.session.room.?.id);
            host.roomSynced(if (room) |found| rtcRoom(found) else null, if (room) |found| found.call orelse .{} else .{}, now);
        }
    }
    if (shown == null or !host.session.isIn(shown.?.id)) host.leaveRoom(now);
    if (self.calls.wants_accept) |video| {
        // Nobody knows of a lobby. A call that runs has to be left first.
        if (host.session.machine.state == .preview or host.session.machine.state == .failed) host.session.cancel(now);
        self.takeEngineBack(host);
        if (self.calls.is_lent) self.calls.wants_accept = null else self.calls.accept(video);
    }
    host.update(now);
    switch (host.session.machine.state) {
        .connected => if (self.rtc_connected_at == null) {
            self.rtc_connected_at = now;
            if (shown) |room| if (room.is_call and host.session.isIn(room.id) and !self.settings.calls.open_voice_view) {
                self.showCall(false);
                c.frameIn(0);
            };
        },
        .reconnecting => {},
        else => self.rtc_connected_at = null,
    }
    self.takeEngineBack(host);
    if (self.calls.is_lent) {
        if (!self.calls.devices.is_known and host.session.devices.items.len > 0) self.calls.devices.update(host.session.devices.items);
        // Until the lobby has another choice, that of the settings counts.
        for (std.enums.values(MediaEngine.DeviceKind)) |kind| if (host.session.selected.get(kind) == null) host.session.selectDevice(kind, self.settings.calls.device(kind).text());
    }
    self.sendRtc(host, now);
    if (host.session.machine.state == .idle) return;
    if (host.session.nextDeadline()) |at| c.frameIn(@max(0.01, @as(f32, @floatFromInt(at -| now)) / 1000));
}

/// Gives the requests that are due to the worker.
fn sendRtc(self: *Workspace, host: *Rtc.Host, now_ms: u64) void {
    while (host.session.takeTask(now_ms) catch null) |task| {
        const id = task.id;
        self.worker.submitRtc(task) catch host.complete(id, .failed, now_ms);
    }
}

/// Once neither a call nor a lobby needs it.
fn takeEngineBack(self: *Workspace, host: *Rtc.Host) void {
    if (!self.calls.is_lent or host.session.machine.state != .idle) return;
    host.pictures.release();
    host.session.engine = null;
    self.calls.takeBack(host.session.last_media);
}

/// The engine has news, and a hidden window may draw no frame.
pub fn pollCalls(self: *Workspace, io: std.Io) void {
    self.calls.poll();
    if (!self.calls.is_lent) return;
    const host = &self.rtc.?;
    const now = wallMs(io);
    host.session.update(now);
    self.sendRtc(host, now);
}

/// Signing out: all media stops now. True while the others are still told, for at most
/// `CallController.leave_ms`.
pub fn leaveCalls(self: *Workspace, io: std.Io) bool {
    if (self.rtc) |*host| {
        host.pictures.release();
        host.session.cancel(wallMs(io));
        host.session.engine = null;
        self.calls.is_lent = false;
    }
    const is_sending = self.calls.leave();
    return self.isLeavingRtc(io) or is_sending;
}

pub fn isLeavingCalls(self: *Workspace, io: std.Io) bool {
    return self.isLeavingRtc(io) or self.calls.isSending();
}

fn isLeavingRtc(self: *Workspace, io: std.Io) bool {
    const host = if (self.rtc) |*host| host else return false;
    const now = wallMs(io);
    host.session.update(now);
    self.sendRtc(host, now);
    return host.session.machine.state == .leaving;
}

/// The call of the room, its lobby, or why there is none now.
fn viewCallRoom(self: *Workspace, c: *ui.Context, sys: design.System, io: std.Io, room: Inbox.Room) void {
    const host = if (self.rtc) |*host| host else return;
    const now = wallMs(io);
    const state = host.session.machine.state;
    if (!host.session.isIn(room.id) and (state == .idle or state == .failed)) {
        if (self.calls.call.isLive() and !self.calls.call.isRinging()) {
            const box = ui.div(c).column().wFull().grow().center().p(16);
            defer box.end();
            return RtcLobby.note(c, sys, "rtc-busy", .warning, sys.fmt(c, "End the call with {s} first.", .{design.clip(self.calls.title())}), .warning);
        }
        if (self.calls.is_elsewhere) {
            const box = ui.div(c).column().wFull().grow().center().p(16);
            defer box.end();
            return RtcLobby.note(c, sys, "rtc-elsewhere", .warning, self.accounts.callNote(c, sys) orelse sys.tr(not_in_call), .warning);
        }
        if (self.calls.lend()) |lent| {
            host.session.engine = lent.engine;
            host.session.last_media = @max(host.session.last_media, lent.last_session);
            host.session.selected = .{};
        }
        host.openRoom(rtcRoom(room), room.call orelse .{}, now);
        c.frameIn(0);
    }
    if (host.viewRoom(c, sys, rtcRoom(room), &self.avatars, now)) {
        self.showCall(false);
        c.changed = true;
    }
}

/// Who a call in the room would reach. Null if there is not exactly one, or a call cannot be sent.
fn callee(self: *const Workspace, room: Inbox.Room) ?Text {
    if (!self.calls.isAvailable() or room.tombstone != null) return null;
    if (room.encrypted and !(Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready)) return null;
    return room.callPartner(self.calls.env.?.me);
}

/// False if there are none.
fn viewCallButtons(self: *Workspace, c: *ui.Context, sys: design.System, room: Inbox.Room, is_live: bool) bool {
    if (!is_live) return false;
    if (room.is_call) {
        if (design.iconButton(c, "hdr-rtc", if (self.show_messages) .video else .forum, false, sys, if (self.show_messages) sys.t("Show the call") else sys.t("Show the messages"))) self.show_messages = !self.show_messages;
        return true;
    }
    const is_here = if (self.rtc) |*host| host.session.isActive() and host.session.isIn(room.id) else false;
    if (self.show_call or is_here) {
        if (design.iconButton(c, "hdr-rtc", if (self.show_call) .forum else .video, false, sys, if (self.show_call) sys.t("Show the messages") else sys.t("Show the call"))) self.showCall(!self.show_call);
        return true;
    }
    // One call at a time. The other rooms have the picture or the bar for it.
    if (self.calls.call.isLive() or self.rtc != null and self.rtc.?.session.isActive()) return false;
    const group = self.hasGroupCall(room);
    const peer = if (group) null else self.callee(room);
    if (!group and peer == null) return false;
    for ([_]bool{ false, true }) |video| {
        if (!design.iconButton(c, if (video) "hdr-video" else "hdr-call", if (video) .video else .phone, false, sys, if (video) sys.t("Start a video call") else sys.t("Start a voice call"))) continue;
        if (peer) |user| self.calls.place(room.id, user, video) else self.openGroupCall(video);
        break;
    }
    return true;
}

/// Whether a call in the room is one that everybody can join: with more than two people in it, or once
/// somebody began one.
fn hasGroupCall(self: *const Workspace, room: Inbox.Room) bool {
    if (!self.calls.isAvailable() or room.tombstone != null or room.call == null) return false;
    return room.joined_member_count > 2 or room.rtc != null;
}

/// Shows the lobby. Nobody learns of it before Join.
fn openGroupCall(self: *Workspace, video: bool) void {
    self.showCall(true);
    if (self.rtc) |*host| host.session.setCamera(video);
}

/// Tells in the room that a call runs there.
fn viewCallNote(self: *Workspace, c: *ui.Context, sys: design.System, room: Inbox.Room) void {
    if (self.show_call or room.rtc == null or !self.hasGroupCall(room)) return;
    // The bar at the top, or the button, leads to the own one.
    if (self.calls.call.isLive() or self.rtc != null and self.rtc.?.session.isActive()) return;
    const words = Rtc.RtcRoomBadge.countText(c, sys, room.rtc.?) orelse return;
    ui.key(c, "room-call");
    if (design.statusBanner(c, sys, .phone, words, sys.t("Show the call"), .success)) {
        if (room.is_call) self.showCall(true) else self.openGroupCall(false);
        c.changed = true;
    }
}

/// Where the small picture of a call may be: over the timeline and not the composer, or over a page
/// that has none. As of the last frame.
fn callArea(self: *const Workspace, c: *const ui.Context, compact: bool) ?ui.Rect {
    const has_composer = self.main_view == .timeline and (!compact or self.show_room) and self.selected != null;
    const room = findRoom(self.worker.rooms.items, self.selected orelse "");
    if (!has_composer or room != null and self.showsCall(room.?, compact)) return .{ .x = 0, .y = 48, .w = c.size.w, .h = @max(0, c.size.h - 48) };
    const chat = c.rects.get(self.chat_id) orelse return null;
    const composer = c.rects.get(self.composer_id) orelse return null;
    const top = chat.y + 49;
    return .{ .x = chat.x, .y = top, .w = chat.w, .h = composer.y - top };
}

/// What the pages of a frame are about.
const Shown = struct {
    rooms: []const Inbox.Room,
    spaces: []const Inbox.Space,
    space: ?Inbox.Space,
    active: ?Inbox.Room,
    user_id: Text,
    mentions: u64,
    has_call_picture: bool = false,
};

fn showsSidebar(self: *const Workspace, c: *const ui.Context, active: ?Inbox.Room) bool {
    const compact = c.size.w < design.space.compact_breakpoint;
    return if (compact)
        (self.main_view == .timeline and (!self.show_room or active == null))
    else
        !self.settings.sidebars.is_list_hidden;
}

/// The rail, the room list, and the page beside them.
fn viewPages(
    self: *Workspace,
    c: *ui.Context,
    io: std.Io,
    system: design.System,
    session: ?*const @import("matrix").auth.Session,
    preset: *usize,
    shown_now: Shown,
) void {
    const tk = system.tokens;
    const compact = c.size.w < design.space.compact_breakpoint;
    const rooms = shown_now.rooms;
    const spaces = shown_now.spaces;
    const space = shown_now.space;
    const active = shown_now.active;
    const user_id = shown_now.user_id;

    // A. Spaces Rail (desktop only; collapses automatically on <780px)
    if (!compact) {
        self.viewSpacesRail(c, system, shown_now.mentions, rooms, spaces);
        design.vLine(c, tk.outline_variant);
    }

    // B. Conversation Sidebar (as wide as the user likes on the desktop, full width single-pane on compact when no room selected)
    const show_sidebar = self.showsSidebar(c, active);
    if (show_sidebar) {
        ui.key(c, "ws-side");
        const side_w: f32 = if (compact) c.size.w else self.sideWidths(c).list;
        const side = ui.div(c).column().w(side_w).hFull().bg(tk.surface_low);
        defer side.end();

        {
            const heading = ui.div(c).row().wFull().h(48).pl(if (space != null) 6 else 12).pr(8).itemsCenter().gap(4).bg(tk.surface_low);
            defer {
                heading.end();
                if (ContextMenu.asked(c, heading)) |at| self.list_menu.openAt(c, empty_list, at);
            }
            if (space) |selected_space| {
                if (self.parentSpace(spaces, selected_space)) |parent| {
                    if (design.iconButton(c, "sb-parent-space", .chevron_left, false, system, system.fmt(c, "Back to {s}", .{design.clip(parent.title)}))) self.openSpaceMode(rooms, parent, .back);
                }
                const is_on = self.main_view == .space_overview;
                const name = ui.div(c).row().grow().minW(0).h(32).px(6).gap(8).itemsCenter().rounded(system.radius).hover(tk.surface_high).control().tooltip(system.t("Space overview"), .{});
                ui.access.describe(c, name.index, .{ .role = .button, .label = system.t("Space overview"), .selected = is_on });
                if (selected_space.avatar_url) |url| self.avatars.space(c, system, url, selected_space.title, 22) else design.icon(c, .spaces, 16, tk.on_surface_variant);
                ui.text(c, design.clip(selected_space.title), .{ .size = system.size(.message), .weight = .semibold, .truncate = .ellipsis });
                name.end();
                if (c.interact(name.index, .{ .focusable = true }).clicked) self.toggleOverview(selected_space);
            } else {
                const name = ui.div(c).row().grow().minW(0);
                ui.text(c, system.t("Home"), .{ .size = system.size(.message), .weight = .semibold, .truncate = .ellipsis });
                name.end();
            }
            if (design.iconButton(c, "sb-menu", .more, self.list_menu.isOpenFor(whole_list), system, system.t("List options"))) self.list_menu.open(c, whole_list);
            if (design.iconButton(c, "sb-create", .plus, self.create_menu.isOpenFor("sb-create"), system, system.t("Create or join"))) self.create_menu.openFrom(c, .all, "sb-create");
        }
        design.hLine(c, tk.outline_variant);

        {
            const controls = ui.div(c).column().wFull().p(if (self.settings.compact_sidebar) 8 else 10).gap(8);
            defer controls.end();
            {
                const bar = ui.div(c).row().wFull().gap(2).itemsCenter();
                defer bar.end();
                const search = ui.div(c).grow().minW(0);
                _ = ui.textField(c, &self.query, .{ .placeholder = system.t("Filter rooms…"), .width = .fill, .size = system.control });
                self.trackEditId(self.query.last_id);
                search.end();
                if (design.iconButton(c, "sb-filters", .filter, self.settings.list_filters, system, if (self.settings.list_filters) system.t("Hide filters") else system.t("Show filters"))) self.toggleFilters();
            }
            if (self.settings.list_filters) {
                const pills = ui.div(c).row().wFull().gap(4).wrapRows(4);
                defer pills.end();
                for ([_]RoomFilter{ .unread, .direct, .rooms, .mentions }, [_]Text{ system.t("Unreads"), system.t("People"), system.t("Rooms"), system.t("Mentions") }) |filter, label| {
                    ui.key(c, c.print("filter:{t}", .{filter}));
                    // They share the width, so that they fit on one line.
                    const pill: u32 = @intCast(c.nodes.items.len);
                    defer {
                        c.node(pill).style.grow = 1;
                        c.node(pill).style.padding = .xy(5, 0);
                    }
                    if (design.listPill(c, system, label, self.room_filter == filter)) self.room_filter = if (self.room_filter == filter) .all else filter;
                }
            }
        }
        design.hLine(c, tk.outline_variant);

        // Conversation list
        ui.key(c, c.print("room-list:{d}", .{self.session_generation}));
        const list = ui.div(c).column().wFull().grow().scrollY().p(6).gap(list_gap);
        self.trackScrollId(list.c.node(list.index).id);
        // The rail has the Spaces.
        if (self.invites.view(c, system, self.worker.rooms.invites, &self.avatars, if (compact) .all else .rooms)) |event| self.handleInvite(c, event);
        const subspaces = childSubSpaces(c.alloc(), spaces, space);
        const entries = self.listedEntries(c.alloc(), rooms, spaces, space);
        self.viewSections(c, system, list, rooms, spaces, entries, space, session != null);
        if (entries.len == 0 and (self.isFiltered() or subspaces.len == 0)) {
            if (session != null and space == null and self.room_filter == .direct and self.query.text().len == 0) {
                const empty = ui.div(c).column().wFull().p(16).itemsCenter().gap(10);
                ui.text(c, system.t("No direct messages yet"), .{ .size = system.size(.label), .weight = .semibold });
                if (ui.button(c, system.t("Start one"), .{ .variant = .primary, .size = system.size(.label), .focusable = true }).clicked) self.new_message.open(c, "");
                empty.end();
            } else if (rooms.len > 0) {
                if (OnboardingEmpty.emptyFilter(c, system, system.t("No matching rooms"), system.t("Nothing matches the search and the filters."), system.t("Clear filters"))) {
                    // Without a filter, the Space itself has no rooms.
                    if (!self.isFiltered()) self.selectSpace(null);
                    self.query.set("");
                    self.room_filter = .all;
                    c.changed = true;
                }
            } else if (self.worker.rooms.items.len == 0 and self.worker.isBusy() and !self.worker.ready) {
                const skel = ui.div(c).column().wFull().p(6).gap(6);
                ui.text(c, system.t("Loading rooms…"), .{ .size = system.size(.label), .color = c.theme.muted });
                design.skeletonRoomRow(c, "skel-0", system, 1.0);
                design.skeletonRoomRow(c, "skel-1", system, 0.72);
                design.skeletonRoomRow(c, "skel-2", system, 0.48);
                skel.end();
            } else {
                const empty = ui.div(c).column().wFull().p(16).itemsCenter().gap(6);
                design.icon(c, .inbox, 20, tk.on_surface_variant);
                ui.text(c, system.t("No rooms yet"), .{ .size = system.size(.label), .weight = .semibold, .color = system.theme.text });
                ui.text(c, system.t("Join a room or write to someone, and it shows here."), .{ .size = system.size(.caption), .color = c.theme.muted, .wrap = true, .text_align = .center });
                empty.end();
            }
        }
        list.end();
        if (ContextMenu.asked(c, list)) |at| self.list_menu.openAt(c, empty_list, at);

        const keys_closed = switch (self.worker.crypto.getStatus()) {
            .locked, .failed => true,
            .ready, .closed, .disabled => false,
        };
        const is_degraded = self.reader.failed or keys_closed or self.worker.outbox_failure != null;
        const sync_dot = if (self.worker.storage_failed or self.worker.isConnectionLost()) tk.@"error" else if (is_degraded) tk.warning else if (session == null) tk.on_surface_variant else if (self.worker.ready) tk.success else tk.info;
        const sync_label = if (session == null) system.t("Preview") else if (self.worker.storage_failed) system.t("Storage unavailable") else if (self.worker.isConnectionLost()) system.t("Offline") else if (self.reader.failed) system.t("Showing cached messages") else if (keys_closed) system.t("Keys not open") else if (self.worker.outbox_failure != null) system.t("Messages waiting") else if (self.worker.ready) system.t("Synced") else system.t("Syncing…");
        if (self.worker.storage_failed or self.worker.isConnectionLost() or is_degraded) {
            design.hLine(c, tk.outline_variant);
            const strip = ui.div(c).row().wFull().px(10).py(6).itemsCenter().gap(6).bg(tk.surface_lowest);
            design.icon(c, if (self.worker.isConnectionLost()) .wifi_off else .warning, 13, sync_dot);
            if (design.textLink(c, system, system.t("Connection details"), .caption)) self.openSettings(c, .connection);
            strip.end();
        }
        if (self.rtc) |*host| {
            if (host.viewDock(c, system, side_w, wallMs(io))) |id| {
                self.returnToCall(id);
                c.changed = true;
            }
        }
        if (self.calls.isShown() and !self.calls.is_full and !shown_now.has_call_picture) {
            CallOverlay.dock(c, system, &self.calls);
        }
        design.hLine(c, tk.outline_variant);
        {
            // Trouble goes first.
            const is_synced = session != null and self.worker.ready and !self.worker.storage_failed and !self.worker.isConnectionLost() and !is_degraded;
            const presence = if (is_synced) self.presence.own(&self.worker, user_id) else null;
            const status_label = if (presence) |entry| Presence.words(c, system, entry) else sync_label;
            const dock = ui.div(c).row().wFull().px(8).py(8).itemsCenter().gap(4).bg(tk.surface_lowest);
            defer dock.end();
            {
                ui.key(c, "dock-account");
                const account = ui.div(c).row().grow().minW(0).px(6).py(4).itemsCenter().gap(8).rounded(system.radius).hover(tk.surface_high).tooltip(c.print("{s} · {s}", .{ design.clip(design.localpart(user_id)), status_label }), .{}).control();
                const label = system.fmt(c, "Account, {s}, {s}", .{ design.clip(design.localpart(user_id)), status_label });
                // The way to the other accounts, so it tells what waits there.
                const others = self.accounts.others;
                const has_news = self.accounts.entries.len > 0 and others.unread + others.mentions > 0;
                ui.access.describe(c, account.index, .{ .role = .button, .label = if (has_news) c.print("{s}, {s}", .{ label, self.accounts.label(c, system) }) else label });
                const hit = c.interact(account.index, .{ .focusable = true });
                {
                    const av = ui.div(c).size(32, 32).roundedFull().bg(tk.surface_high).border(tk.outline_variant).borderW(1).center();
                    self.avatars.view(c, av, user_id, initial(user_id), 32, 16, 11);
                    if (presence) |entry| Presence.mark(c, system, entry.presence, 32) else {
                        const dot = ui.div(c).absolute().offset(22, 22).size(10, 10).roundedFull().bg(sync_dot).border(tk.surface_lowest).borderW(2);
                        dot.end();
                    }
                    av.end();
                }
                {
                    const info = ui.div(c).column().grow().minW(0).gap(1);
                    ui.text(c, design.clip(design.localpart(user_id)), .{ .size = system.size(.body), .weight = .semibold, .color = system.theme.text, .truncate = .ellipsis });
                    ui.text(c, if (presence) |entry| Presence.messageOf(entry) orelse status_label else status_label, .{ .size = system.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                    info.end();
                }
                if (has_news) design.countBadge(c, system, others.unread, others.mentions);
                account.end();
                if (hit.clicked) self.profile_card.open(c);
                self.dock_status = status_label;
            }
            const actions = ui.div(c).row().itemsCenter().gap(2);
            if (compact) {
                if (design.iconButton(c, "sb-spaces-m", .spaces, false, system, system.t("Spaces"))) self.main_view = .space_overview;
                if (design.iconButton(c, "sb-notifications-m", .bell, false, system, system.t("Notifications"))) self.main_view = .notifications;
                if (self.accounts.entries.len > 0 and design.iconButton(c, "sb-accounts-m", .users, false, system, self.accounts.label(c, system))) self.accounts.open(c);
                if (design.iconButton(c, "sb-settings-m", .settings, false, system, system.t("Settings"))) self.openSettings(c, null);
            } else {
                if (design.iconButton(c, "dock-theme", .contrast, false, system, system.t("Next theme"))) {
                    design.cycleTheme(c, preset, &self.customization);
                }
                if (design.iconButton(c, "dock-settings", .settings, false, system, system.fmt(c, "Settings ({s})", .{system.keys(",")}))) self.openSettings(c, null);
            }
            actions.end();
        }
        if (compact) return;
    }
    if (!compact and show_sidebar) self.sidebars.handle(c, system, .list, self.sideWidths(c), &self.settings.sidebars);

    // Screens that take the place of the timeline
    switch (self.main_view) {
        .home => {
            switch (Home.view(c, system, .{
                .user_id = user_id,
                .rooms = rooms,
                .spaces = spaces,
                .is_live = session != null,
                .is_offline = self.worker.offline,
                .is_loading = session != null and rooms.len == 0 and !self.worker.ready and !self.worker.offline,
                .has_failed = rooms.len == 0 and self.worker.storage_failed,
                .active = if (active) |r| r.title else null,
                .avatars = &self.avatars,
                .recent = &self.recent_rooms,
            })) {
                .back => self.main_view = .timeline,
                .find => self.openQuickSwitcher(c),
                .new_message => self.new_message.open(c, ""),
                .explore => {
                    if (space != null) self.selectSpace(null);
                    self.main_view = .space_overview;
                    c.changed = true;
                },
                .create_room => self.create.open(c, .room, null),
                .create_space => self.create.open(c, .space, null),
                .open => |id| {
                    if (findSpace(spaces, id)) |s| self.openSpace(rooms, s) else self.goToRoom(id);
                    c.changed = true;
                },
                .menu => |id| self.openRoomMenu(c, id, null),
                .none => {},
            }
            return;
        },
        .notifications => {
            switch (NotificationsPage.view(c, system, .{
                .rooms = rooms,
                .invites = self.worker.rooms.invites,
                .answers = &self.invites,
                .loading = rooms.len == 0 and !self.worker.ready and !self.worker.offline,
                .failed = rooms.len == 0 and self.worker.storage_failed,
                .avatars = &self.avatars,
            })) {
                .none => {},
                .back => self.main_view = .timeline,
                .open => |id| {
                    // Selecting it again would close its thread and its reply.
                    if (!std.mem.eql(u8, id, self.selected orelse "")) self.queueSelect(id) else self.opened(id);
                    self.show_room = true;
                    self.main_view = .timeline;
                    c.frameIn(0);
                    c.changed = true;
                },
                .answer => |choice| self.answerInvite(c, choice),
                .show_invite => |id| self.handleInvite(c, .{ .show = id }),
            }
            return;
        },
        .invite => {
            const invite = self.findInvite(self.invite_open) orelse return;
            switch (self.invites.page(c, system, invite, &self.avatars)) {
                .none => {},
                .back => self.main_view = .timeline,
                .accept, .decline => |_, answer| self.answerInvite(c, .{ .room_id = invite.room_id, .accept = answer == .accept }),
            }
            return;
        },
        .space_overview => {
            if (session == null and space != null) self.spaces.showPreview(space.?.id, &SpaceOverview.sample_directory);
            const s_act = self.spaces.view(c, system, .{
                .space = space,
                .rooms = rooms,
                .spaces = spaces,
                .status_notice = self.noticeAt(.spaces),
                .is_live = session != null,
                .avatars = &self.avatars,
            });
            switch (s_act) {
                .invite => if (space) |s| self.invite.open(c, s.id),
                .settings => if (space) |s| {
                    self.manage(s.id, .general);
                    c.changed = true;
                },
                .menu => |id| self.openRoomMenu(c, id, null),
                .create => |kind| self.create.open(c, kind, if (space) |s| s.id else null),
                .create_menu => self.create_menu.open(c, .all),
                .back_to_timeline => self.leaveSpace(c),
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
                    const id = self.worker.submit(request);
                    self.spaces.submitted(request, id);
                    if (request == .join_room) {
                        if (id == null) self.setNotice(.spaces, .failed, system.t("Could not send the request.")) else self.setNotice(.spaces, .progress, system.t("Joining room…"));
                    }
                    if (request == .update_space_children) {
                        if (id) |action_id| self.echoes.setChildren(request.update_space_children, action_id) else self.setNotice(.spaces, .failed, system.t("Could not change the Space."));
                    }
                    c.changed = true;
                },
                .none => {},
            }
            return;
        },
        .media_files => {
            self.handleMedia(c, system, self.media.viewFull(
                c,
                system,
                if (active) |r| r.title else system.t("Workspace"),
                self.media_reader.messages.items,
                self.olderMedia(),
                &self.image_cache,
                &self.playback,
                if (active) |r| r.members else &.{},
                session == null,
                self.noticeAt(self.roomPlace()),
            ));
            return;
        },
        .search => {
            const found = self.search.view(c, system, .{
                .io = io,
                .worker = &self.worker,
                .rooms = rooms,
                .room = active,
                .signed_in = session != null,
                .notice = self.noticeAt(.search),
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
                    } else self.setNotice(.search, .failed, system.t("You are no longer in that room."));
                    c.changed = true;
                },
            }
            return;
        },
        .timeline => {},
    }

    // C. Main Timeline Region (keyed identically across compact/desktop resize for scroll ID stability)
    ui.key(c, "ws-chat");
    const chat = ui.div(c).column().grow().hFull().clip();
    self.chat_id = c.node(chat.index).id;
    if (session != null and active != null) {
        // Nothing goes to a room that was replaced.
        const covered = self.isCovered() or active.?.tombstone != null or self.showsCall(active.?, compact);
        if (!covered) c.acceptDrop(chat.index);
        if (!covered) self.takePaste(c, io);
        if (if (covered) null else c.dropAt(chat.index)) |drop| {
            if (drop.urls.len > 0) {
                if (ImageCache.pathFromDropUrl(gpa, drop.urls[0]) catch null) |local_path| {
                    defer gpa.free(local_path);
                    _ = self.stageAttachment(io, local_path);
                } else {
                    self.setStagedNotice(system.t("Drop a local file to attach it."));
                }
            } else {
                self.setStagedNotice(system.t("Drop a local file to attach it."));
            }
        }
    }
    const side_place = self.sidePlace(c);
    defer {
        if ((side_place == .over or side_place == .page) and active != null) {
            // Under the header of the room, whose buttons close it, unless it has one of its own.
            const top: f32 = if (side_place == .over) 49 else 0;
            const h = if (c.rects.get(self.chat_id)) |rect| rect.h else c.size.h;
            const over = ui.div(c).absolute().offset(0, top).wFull().h(@max(0, h - top)).layer(2).row().justifyEnd();
            if (side_place == .page) {
                // For a screen reader, only the page is there.
                var under = c.node(chat.index).first_child;
                while (under != over.index) : (under = c.node(under).next) ui.access.hide(c, under);
            }
            self.viewSidePanel(c, io, system, active.?, user_id, session == null);
            over.end();
        }
        chat.end();
        if (side_place == .beside and active != null) self.viewSidePanel(c, io, system, active.?, user_id, session == null);
    }

    const room = active orelse {
        const empty = ui.div(c).sizeFull().center();
        ui.text(c, system.t("Your messages show here"), .{ .color = c.theme.muted });
        empty.end();
        return;
    };

    // Room header
    {
        const tight_header = side_place == .beside and c.size.w < 1200;
        const header = ui.div(c).row().wFull().h(48).itemsCenter().gap(if (compact or tight_header) 6 else 12).px(if (compact or tight_header) 10 else 16).bg(tk.surface_lowest);
        if (compact and design.link(c, system, system.t("Rooms"))) self.show_room = false;
        const presence = if (session == null) null else if (Presence.partner(room)) |other| self.worker.presenceOf(other) else null;
        const crypto_status = self.worker.crypto.getStatus();
        const can_send_encrypted = Inbox.Crypto.enabled and crypto_status == .ready;
        const room_status = if (session == null) (sampleTopic(room.id) orelse system.t("Preview")) else if (room.encrypted and !can_send_encrypted) system.t("Read only") else design.clipTo(std.mem.trim(u8, room.topic, " \t\r\n"), 300);
        if (!compact) {
            const left = ui.div(c).row().grow().minW(0).itemsCenter().gap(10).clip();
            {
                var title_grp = ui.div(c).row().minW(0).itemsCenter().gap(8);
                if (presence != null) title_grp = title_grp.grow();
                self.avatars.roomMark(c, system, room, 24);
                headerTitle(c, system, room.title, presence);
                title_grp.end();
            }
            if (!tight_header and room_status.len > 0) {
                ui.div(c).w(1).h(16).bg(tk.surface_highest).end();
                // The name of the room comes first where both do not fit.
                const topic_wrap = ui.div(c).row().w(0).grow().minW(0).itemsCenter().clip();
                ui.text(c, room_status, .{ .size = system.size(.label), .color = tk.on_surface_variant, .truncate = .ellipsis });
                topic_wrap.end();
            }
            left.end();

            {
                const right = ui.div(c).row().itemsCenter().gap(4);
                if (!tight_header) {
                    const status_grp = ui.div(c).row().px(8).py(4).itemsCenter().gap(6);
                    // Beside a number of people, a dot for all well would read as who is online.
                    if (session != null and (self.worker.isConnectionLost() or self.worker.storage_failed))
                        ui.div(c).size(6, 6).roundedFull().bg(tk.warning).end()
                    else if (session != null and !self.worker.verified)
                        ui.div(c).size(6, 6).roundedFull().bg(tk.info).end();
                    const metric = if (session == null)
                        system.count(c, 14, "1 member", "{d} members")
                    else if (self.worker.isConnectionLost())
                        system.t("Offline")
                    else if (room.joined_member_count > 0)
                        system.count(c, room.joined_member_count, "1 member", "{d} members")
                    else if (!self.worker.verified)
                        system.t("Syncing…")
                    else
                        system.t("Online");
                    ui.text(c, metric, .{ .size = system.size(.caption), .color = tk.on_surface_variant });
                    status_grp.end();
                }
                if (session != null) self.viewKnockBadge(c, system, room.id);
                _ = self.viewCallButtons(c, system, room, session != null);
                self.threadsButton(c, system);
                if (design.iconButton(c, header_menu, .more, self.more_menu.isOpenFor(header_menu), system, system.t("More about this room"))) self.more_menu.open(c, header_menu);
                const panel_at = c.nodes.items.len;
                if (design.iconButton(c, "hdr-panel", .panel_right, self.side_panel_open, system, system.t("Side panel"))) {
                    self.side_panel_open = !self.side_panel_open;
                }
                design.tipKeys(c, system, panel_at, system.t("Side panel"), .side_panel);
                right.end();
            }
        } else {
            const title_grp = ui.div(c).row().grow().minW(0).itemsCenter().gap(8).clip();
            self.avatars.roomMark(c, system, room, 24);
            headerTitle(c, system, room.title, presence);
            title_grp.end();
            const right = ui.div(c).row().itemsCenter().gap(4);
            if (session != null) self.viewKnockBadge(c, system, room.id);
            const has_calls = self.viewCallButtons(c, system, room, session != null);
            if (design.iconButton(c, "hdr-search-m", .search, self.quick_switcher_open, system, system.t("Quick switcher"))) {
                if (self.quick_switcher_open) self.quick_switcher_open = false else self.openQuickSwitcher(c);
            }
            self.threadsButton(c, system);
            // There is no room for all, and the menu has it too.
            if (!has_calls and design.iconButton(c, "hdr-media-m", .folder, false, system, system.t("Media and files"))) self.openMedia(c);
            if (design.iconButton(c, "hdr-details-m", .panel_right, false, system, system.t("Side panel"))) self.openSide(c, .details);
            if (design.iconButton(c, header_menu, .more, self.more_menu.isOpenFor(header_menu), system, system.t("More about this room"))) self.more_menu.open(c, header_menu);
            right.end();
        }
        header.end();
    }
    design.hLine(c, tk.outline_variant);

    if (self.reader.failed) {
        if (design.statusBanner(c, system, .warning, system.t("Could not refresh messages"), system.t("Reload"), .warning)) {
            self.reader.dirty = true;
            c.changed = true;
        }
    }

    if (session != null and self.showsCall(room, compact)) return self.viewCallRoom(c, system, io, room);
    if (session != null) self.viewCallNote(c, system, room);

    var messages: []const Inbox.Message = if (session != null) self.reader.messages.items else if (std.mem.eql(u8, room.id, "design")) &sample_messages else &.{.{ .sender = "@morgan:example.org", .time = "10:24", .body = system.t("Encrypted message") }};
    if (session != null) self.maybeSendReadReceipt(c, io, room.id, messages);
    if (session) |s| {
        const ready = Inbox.Crypto.enabled and self.worker.crypto.getStatus() == .ready;
        self.message_actions.env = .{
            .io = io,
            .worker = &self.worker,
            .room = room.id,
            .me = s.user_id,
            .can_send = room.tombstone == null and (!room.encrypted or ready),
            .members = room.members,
            .people = system.people,
            .avatars = &self.avatars,
            .packs = self.packsIn(c.alloc(), room),
            .messages = messages,
            .compact = compact,
            .can_redact_others = if (self.moderation.state()) |found| found.redact_others != .denied else false,
            .can_pin = if (self.moderation.state()) |found| found.pin != .denied else false,
            .pinned = room.pinned_event_ids,
            .generation = self.session_generation,
            .seen_edit_ids = &self.seen_edit_ids,
        };
        if (self.message_actions.update()) |ms| c.frameIn(@as(f32, @floatFromInt(ms)) / 1000);
        messages = self.message_actions.project(c.alloc());
        messages = self.echoes.messages(c.alloc(), room.id, s.user_id, self.worker.offline, messages, self.reader.finished);
        self.shown_messages = messages;
        // Also a deletion that is still on its way.
        self.playback.check(messages, self.media_reader.messages.items, self.media_reader.has_older);
        self.message_actions.env.?.shown = messages;
        switch (self.threads.started(messages, s.user_id, room.id)) {
            .waiting => {},
            .failed => |transaction_id| {
                // The form still has it all, to try again.
                _ = self.worker.dismissOutbox(&transaction_id);
                self.setActiveThreadRoot(null);
                self.openSide(c, .threads);
                c.changed = true;
            },
            .root => |root| self.beginAnswers(c, room.id, root),
        }
        const open_root = if (self.showsSide(c, .threads)) self.active_thread_root else null;
        if (open_root != null) self.message_actions.env.?.open_root = open_root;
        self.threads.see(gpa, messages, s.user_id, room.id, if (c.input.window_active and !self.hasDialog()) open_root else null);
        self.threads.update(c, system, messages, s.user_id, room.id);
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
        .open_thread => |thread| {
            self.setActiveThreadRoot(thread);
            self.openSide(c, .threads);
        },
        .too_old => self.setStagedNotice(system.t("This message is too old to jump to.")),
    };
    self.viewPredecessor(c, system, rooms, room);
    self.viewTimeline(c, io, room, messages, session != null, if (session) |s| s.user_id else null);
    if (session != null and self.settings.show_typing) self.viewTyping(c, system, room);

    if (self.message_actions.open_user) |user| {
        self.message_actions.open_user = null;
        defer gpa.free(user);
        if (self.message_actions.open_user_at) |at| {
            self.moderation.person_menu.open(c, user, at);
            self.moderation.person_menu.in_thread = true;
        } else self.moderation.open(c, user);
    }
    if (self.message_actions.open_thread) |thread| {
        self.message_actions.open_thread = null;
        defer gpa.free(thread);
        self.setActiveThreadRoot(thread);
        self.openSide(c, .threads);
        if (self.threadDraft(room.id, thread)) |entry| entry.draft.buffer.focus() else |_| {}
        c.changed = true;
    }
    design.hLine(c, tk.outline_variant);

    if (session != null) {
        if (c.input.drag_over) |drag_pt| {
            if (c.rects.get(chat.c.node(chat.index).id)) |r| {
                if (r.contains(drag_pt)) {
                    const drop_bar = ui.div(c).row().wFull().px(18).py(6).itemsCenter().gap(8).bg(tk.primary_container);
                    design.icon(c, .paperclip, 14, tk.on_primary_container);
                    ui.text(c, system.t("Drop the file to attach it"), .{ .size = system.size(.label), .weight = .medium, .color = tk.on_primary_container });
                    drop_bar.end();
                }
            }
        }
    }

    // Composer
    ui.key(c, "ws-composer");
    const composer = ui.div(c).column().wFull().px(self.readingMargin(c, if (compact) 12 else 18)).py(10).gap(6).bg(tk.surface_low);
    self.composer_id = c.node(composer.index).id;
    defer composer.end();
    const crypto_status = self.worker.crypto.getStatus();
    const can_send_encrypted = Inbox.Crypto.enabled and crypto_status == .ready;

    if (session != null) {
        self.renderTransferBar(c, io, system, false);
    }

    self.message_actions.failures(c, system);
    const is_transfer = if (self.action_notice) |notice| notice.is_transfer else false;
    if (!is_transfer) if (self.noticeAt(.ofRoom(room.id))) |msg| {
        ui.text(c, msg, .{ .size = system.size(.caption), .color = if (self.action_notice.?.kind == .failed) tk.warning else tk.on_surface_variant, .wrap = true });
    };

    if (session == null) {
        ui.text(c, if (room.encrypted) system.t("Encrypted rooms are read only until encryption is ready.") else system.t("Preview mode. Sign in to send messages."), .{ .size = system.size(.label), .color = c.theme.muted, .wrap = true });
    } else if (room.tombstone) |stone| {
        self.viewReplaced(c, system, shown_now.rooms, room, stone);
    } else if (room.encrypted and !can_send_encrypted) {
        if (self.staged_attachment) |att| {
            var size_buf: [32]u8 = undefined;
            const size_str = MediaFiles.formatBytes(&size_buf, att.size);
            const bar = ui.div(c).row().wFull().px(10).py(6).itemsCenter().gap(8).rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            design.icon(c, .paperclip, 14, tk.warning);
            ui.text(c, c.print("{s} ({s}, {s})", .{ att.filename, @tagName(att.msgtype), size_str }), .{ .size = system.size(.label), .truncate = .ellipsis });
            ui.spacer(c);
            if (design.iconButton(c, "att-remove", .trash, false, system, system.t("Remove"))) {
                self.clearStagedAttachment();
                c.changed = true;
            }
            bar.end();
        }
        if (self.staged_notice) |msg| {
            ui.text(c, msg, .{ .size = system.size(.caption), .color = tk.warning, .wrap = true });
        }
        if (!Inbox.Crypto.enabled) {
            ui.text(c, system.t("Encrypted rooms are read only until encryption is ready."), .{ .size = system.size(.label), .color = c.theme.muted, .wrap = true });
        } else if (crypto_status == .locked) {
            const lock_row = ui.div(c).row().wFull().itemsCenter().gap(10);
            ui.text(c, system.t("The system keyring is locked. Unlock it to send encrypted messages."), .{ .size = system.size(.label), .color = tk.warning, .wrap = true });
            if (design.link(c, system, system.t("Retry"))) {
                self.worker.retry();
                c.changed = true;
            }
            lock_row.end();
        } else if (crypto_status == .closed) {
            ui.text(c, system.t("Opening the encryption keys…"), .{ .size = system.size(.label), .color = c.theme.muted });
        } else {
            ui.text(c, system.t("The encryption keys of this device cannot be opened. Encrypted rooms stay read only."), .{ .size = system.size(.label), .color = tk.@"error", .wrap = true });
        }
    } else if (self.draftEntryAlloc(room.id) catch null) |draft| {
        if (self.worker.storage_failed) {
            ui.text(c, system.t("The local storage cannot be opened, so messages cannot be sent."), .{ .size = system.size(.label), .color = tk.@"error" });
        } else if (self.send_error) {
            ui.text(c, system.t("Could not send the message. Try again."), .{ .size = system.size(.label), .color = tk.@"error" });
        } else if (self.staged_notice) |msg| {
            ui.text(c, msg, .{ .size = system.size(.caption), .color = tk.warning, .wrap = true });
        }

        if (self.staged_attachment) |att| {
            var size_buf: [32]u8 = undefined;
            const size_str = MediaFiles.formatBytes(&size_buf, att.size);
            ui.key(c, "ws-staged-attachment");
            var att_bar = ui.div(c).row().wFull().itemsCenter().gap(8);
            // The player of a voice message has a frame.
            if (att.voice == null) att_bar = att_bar.px(10).py(6).rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
            const picture_key = stagedKey(c, att.id);
            const picture_size = if (att.preview()) |bytes| ui.imageSize(c, picture_key, bytes) else null;
            if (picture_size) |size| {
                _ = ui.image(c, .{ .key = picture_key, .bytes = att.preview().?, .box = ImageCache.fittedBox(@trunc(size.w), @trunc(size.h), 120, 72), .radius = system.radius_sm });
            } else if (att.voice == null) design.icon(c, if (att.msgtype == .image or att.msgtype == .video) .image else .file_text, 14, tk.on_surface_variant);
            if (att.voice) |voice| {
                self.playback.viewOwn(c, system, att.id, att.bytes.?, voice.duration_ms, player_view.barsOf(&voice.waveform));
            } else {
                ui.text(c, att.filename, .{ .size = system.size(.label), .weight = .semibold, .truncate = .ellipsis });
                design.statusChip(c, system, @tagName(att.msgtype), .neutral);
                ui.text(c, if (att.is_sent) system.t("Sending when the picture is ready") else c.print("{s} · {s}", .{ att.content_type, size_str }), .{ .size = system.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
                ui.spacer(c);
            }
            if (design.iconButton(c, "att-remove", if (att.is_sent) .close else .trash, false, system, if (att.is_sent) system.t("Cancel sending") else system.t("Remove"))) {
                if (att.is_sent) self.staged_attachment.?.is_sent = false else self.clearStagedAttachment();
                self.setStagedNotice(null);
                c.changed = true;
            }
            att_bar.end();
        }
        // Not under what fills the window, so that the microphone goes off.
        if (self.picture_viewer.shown == null and !self.playback.expanded and !self.hasDialog()) self.voices.bar(c, system, room.id);
        if (self.held_caption) |caption| if (!self.isSending() and caption.len > 0) {
            ui.text(c, system.fmt(c, "Not sent, comes back when this field is empty: {s}", .{caption}), .{ .size = system.size(.caption), .color = tk.warning, .truncate = .ellipsis });
        };
        const captioned = self.staged_attachment != null and self.held_caption == null;
        const is_recording = self.voices.isIn(room.id);
        const hint = if (is_recording and !self.message_actions.active())
            system.t("Send the recording, or write a message")
        else if (!captioned or self.message_actions.active())
            system.t("Write a message")
        else if (self.staged_attachment.?.voice != null)
            system.t("Send the voice message, or remove it")
        else
            system.t("Add a caption (optional)");

        if (self.locations.banner(c, system, room, session.?.user_id, io)) self.stopShare(room.id);
        self.message_actions.banner(c, system);
        const moded = self.message_actions.active();
        const field_text = self.message_actions.buffer(&draft.buffer);
        const editing = field_text != &draft.buffer;
        self.message_actions.takeFocus(c, field_text);
        if (self.message_actions.sticker) |*sticker| {
            if (std.mem.eql(u8, sticker.room, room.id)) self.sendSticker(room, sticker.image);
            sticker.deinit();
            self.message_actions.sticker = null;
        }
        // Typing with nothing else in use writes to the room, from the first letter on. Space presses
        // a focused button.
        if (field_text.last_id != 0 and !c.focus_is_text and !self.message_actions.isFloating() and !self.isCovered() and self.moderation.confirm == .none and
            c.input.chars.len > 0 and c.input.chars[0] > ' ' and !c.input.ctrl and !c.input.cmd and !c.input.alt)
        {
            c.focus = field_text.last_id;
        }
        self.message_actions.mentions.view(c, system, field_text);
        self.message_actions.roleNote(c, system, field_text);
        if (!moded and !captioned) {
            self.slash.viewHelp(c, system);
            self.slash.view(c, system, field_text);
        }
        self.spelling.view(c, system, field_text);
        ui.key(c, "ws-composer-bar");
        const bar = ui.div(c).row().wFull().p(6).itemsCenter().gap(6).rounded(system.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        const attach_at = c.nodes.items.len;
        self.pressKey(c, "cmp-attach", .upload);
        if (design.iconButton(c, "cmp-attach", .image, self.staged_attachment != null, system, system.t("Attach a photo or video"))) {
            self.openAttachDialog(io, false);
            field_text.focus();
            c.changed = true;
        }
        design.tipKeys(c, system, attach_at, system.t("Attach a photo or video"), .upload);
        if (self.voices.button(c, system, room.id)) {
            self.toggleVoice(room.id);
            // Enter sends what is recorded.
            field_text.focus();
        }
        const emoji_at = c.nodes.items.len;
        self.pressKey(c, system.t("Insert emoji"), .emoji);
        self.message_actions.emojiButton(c, system);
        design.tipKeys(c, system, emoji_at, system.t("Insert emoji"), .emoji);
        // In a narrow window a text needs the space.
        if (!moded and !captioned and (!compact or field_text.text().len == 0)) self.composerMore(c, system);
        ui.key(c, c.print("composer:{d}:{s}:{s}", .{ self.session_generation, room.id, if (editing) self.message_actions.mode.edit.edit.event_id else "" }));
        const field = design.composer(c, system, field_text, hint, system.control);
        const has_content = captioned or is_recording or std.mem.trim(u8, field_text.text(), " \t\r\n").len > 0;
        const clicked = ui.button(c, if (editing) system.t("Save") else system.t("Send"), .{ .variant = if (has_content) .primary else .secondary, .size = system.control, .focusable = true }).clicked;
        bar.end();
        self.message_actions.afterField(c, field, field_text);
        self.updateLocalTyping(c, io, room.id, draft.buffer.text());
        if (field.submitted or clicked) {
            const text = field_text.text();
            const is_empty = std.mem.trim(u8, text, " \t\r\n").len == 0;
            // `moded` is from before the field, which can start an edit.
            if (moded) {
                if (!editing and SlashCommands.isCommand(text)) {
                    self.setStagedNotice(system.t("Commands do not work in a reply. Cancel the reply first."));
                } else if (captioned or is_recording and is_empty) {
                    self.setStagedNotice(if (is_recording or self.staged_attachment.?.voice != null) system.t("Cancel the reply or edit to send the voice message.") else system.t("Remove the attachment to send a reply or an edit."));
                } else {
                    self.message_actions.submit(c, &draft.buffer);
                    self.follow_sent = !editing;
                    self.clearLocalTyping(room.id);
                }
                c.changed = true;
            } else if (captioned) {
                self.sendWithDraft(room, draft);
                c.changed = true;
            } else if (is_recording and (clicked or is_empty)) {
                // As with one that is finished, the text stays. Enter sends a text that was written.
                if (!self.voices.send()) self.setStagedNotice(system.t("The recording was too short."));
                c.changed = true;
            } else if (!is_empty) {
                self.sendTyped(c, io, room, draft);
                c.changed = true;
            }
        }
    }
    return;
}

/// Opens the list of threads, and tells of new answers.
fn threadsButton(self: *Workspace, c: *ui.Context, sys: design.System) void {
    const has_news = self.threads.has_unread;
    ui.key(c, "hdr-threads-box");
    const box = ui.div(c).row();
    defer box.end();
    if (design.iconButton(c, "hdr-threads", .threads, self.showsSide(c, .threads), sys, if (has_news) sys.t("Threads with new replies") else sys.t("Threads"))) {
        self.setActiveThreadRoot(null);
        self.threads.restart(false);
        self.toggleSide(c, .threads);
    }
    if (has_news) ui.div(c).absolute().offset(if (sys.rtl) 3 else 19, 3).size(8, 8).roundedFull().bg(sys.theme.accent).end();
}

const header_menu = "hdr-more";
const composer_menu = "cmp-more";

fn composerMore(self: *Workspace, c: *ui.Context, sys: design.System) void {
    if (design.iconButton(c, composer_menu, .plus, self.more_menu.isOpenFor(composer_menu), sys, sys.t("More to send"))) self.more_menu.open(c, composer_menu);
}

fn viewProfileCard(self: *Workspace, c: *ui.Context, sys: design.System, user_id: Text, is_live: bool) void {
    // Gone with whatever took the window, and with the button that opened it.
    if (self.isModal() or self.dock_status == null) return self.profile_card.close(c);
    switch (self.profile_card.view(c, sys, .{
        .worker = &self.worker,
        .profile = &self.profile,
        .presence = &self.presence,
        .avatars = &self.avatars,
        .user_id = user_id,
        .status = self.dock_status.?,
        .is_live = is_live,
        .has_accounts = self.accounts.entries.len > 0,
    }) orelse return) {
        .edit => self.openSettings(c, .account),
        .switch_account => self.accounts.open(c),
        .feedback => self.openSettings(c, .feedback),
        .sign_out => self.askSignOut(c, .account),
    }
}

fn viewMoreMenu(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System) void {
    if (self.more_menu.at == null) return;
    // Gone with the room, and with whatever took the window.
    const room_id = self.selected orelse return self.more_menu.close(c);
    if (self.main_view != .timeline or self.isModal()) return self.more_menu.close(c);
    if (self.more_menu.isOpenFor(composer_menu)) {
        switch (self.more_menu.view(c, sys, sys.t("More to send"), &.{
            .{ .label = sys.t("Document"), .icon = .paperclip },
            .{ .label = sys.t("Create thread"), .icon = .threads },
            .{ .label = sys.t("Create poll"), .icon = .chart },
            .{ .label = sys.t("Share location"), .icon = .map_pin },
        }) orelse return) {
            0 => self.openAttachDialog(io, true),
            1 => self.beginThread(c),
            2 => self.polls.create(c, room_id),
            else => self.locations.create(c, room_id, ""),
        }
        return;
    }
    const entries = [_]design.MenuEntry{
        .{ .label = sys.t("Threads"), .icon = .threads, .is_current = self.showsSide(c, .threads) },
        .{ .label = sys.t("Pinned messages"), .icon = .pin, .is_current = self.showsSide(c, .pinned) },
        .{ .label = sys.t("Media and files"), .icon = .folder, .is_current = self.showsSide(c, .files) },
        .{ .label = sys.t("Room settings"), .icon = .settings, .apart = true },
    };
    // The preview has none.
    const shown = entries[0..if (self.worker.ready) entries.len else entries.len - 1];
    switch (self.more_menu.view(c, sys, sys.t("More about this room"), shown) orelse return) {
        0 => self.toggleSide(c, .threads),
        1 => self.toggleSide(c, .pinned),
        2 => if (c.size.w < media_panel_min_w) self.openMedia(c) else self.toggleSide(c, .files),
        else => self.manage(room_id, .general),
    }
    c.changed = true;
}

fn stopShare(self: *Workspace, room_id: Text) void {
    if (self.locations.stopping != null) return;
    const id = self.submitFrom(.ofRoom(room_id), .{ .stop_live_location = .{ .room_id = room_id } }) orelse return self.setStagedNotice(self.t("Could not start the command."));
    self.commands.put(gpa, id, {}) catch return;
    self.locations.stopping = id;
}

/// Where the composer of a room that is still in use would be.
fn viewReplaced(self: *Workspace, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, room: Inbox.Room, stone: Inbox.Tombstone) void {
    const tk = sys.tokens;
    ui.key(c, "ws-replaced");
    const box = ui.div(c).column().wFull().p(12).gap(8).rounded(sys.radius).bg(tk.warning_container).border(tk.warning).borderW(1);
    defer box.end();
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        design.icon(c, .warning, 15, tk.on_warning_container);
        const words = ui.div(c).column().grow().minW(0);
        ui.text(c, sys.t("This room has been replaced and takes no new messages."), .{ .size = sys.size(.body), .weight = .semibold, .color = tk.on_warning_container, .wrap = true });
        words.end();
    }
    if (stone.body.len > 0) ui.text(c, design.clipTo(stone.body, 500), .{ .size = sys.size(.label), .color = tk.on_warning_container, .wrap = true });
    if (stone.replacement == null) return;
    const busy = self.follow_action_id != null or self.awaited != null;
    if (ui.button(c, if (busy) sys.t("Joining the new room…") else sys.t("Open new room"), .{ .variant = .primary, .size = sys.size(.label), .focusable = true, .disabled = busy }).clicked and !busy) {
        self.followTo(rooms, room);
        c.changed = true;
    }
}

/// Leads to the messages from before the room was replaced, once its own beginning is loaded.
fn viewPredecessor(self: *Workspace, c: *ui.Context, sys: design.System, rooms: []const Inbox.Room, room: Inbox.Room) void {
    const old = findRoom(rooms, room.predecessor orelse return) orelse return;
    if (self.reader.finished == 0 or self.reader.has_older or self.reader.loading_older or self.reader.has_server_gap) return;
    ui.key(c, "ws-predecessor");
    const bar = ui.div(c).row().wFull().h(34).px(12).itemsCenter().justifyCenter().gap(6).bg(sys.tokens.surface_low);
    defer bar.end();
    if (c.size.w >= design.space.compact_breakpoint) ui.text(c, sys.t("This room goes on from an older one."), .{ .size = sys.size(.label), .color = sys.tokens.on_surface_variant, .truncate = .ellipsis });
    if (ui.button(c, sys.t("View older messages"), .{ .variant = .ghost, .size = sys.size(.label), .focusable = true }).clicked) {
        self.goToRoom(old.id);
        c.changed = true;
    }
}

/// How many ask to join the open room, as far as the user can answer them.
fn pendingKnocks(self: *const Workspace) usize {
    const found = self.moderation.state() orelse return 0;
    if (found.invite == .denied) for (found.knocks) |knock| {
        if (knock.reject != .denied) break;
    } else return 0;
    return found.knocks.len;
}

fn viewKnockBadge(self: *Workspace, c: *ui.Context, sys: design.System, room_id: Text) void {
    // The settings may show another room.
    const count = if (self.managed_id == null) self.pendingKnocks() else 0;
    if (count == 0) return;
    const label = sys.fmt(c, "Join requests ({d})", .{count});
    ui.key(c, "hdr-knocks");
    const box = ui.div(c).row().h(28).px(7).gap(4).itemsCenter().rounded(sys.radius).bg(sys.tokens.surface_high).border(sys.tokens.outline_variant).borderW(1).control().tooltip(label, .{});
    design.icon(c, .users, 14, sys.theme.text);
    ui.text(c, c.print("{d}", .{count}), .{ .size = sys.size(.caption), .weight = .semibold });
    box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = label });
    if (c.interact(box.index, .{ .focusable = true }).clicked) {
        self.manage(room_id, .requests);
        c.changed = true;
    }
}

fn maybeSendReadReceipt(self: *Workspace, c: *ui.Context, io: std.Io, room_id: Text, messages: []const Inbox.Message) void {
    // A message is not read while the window is in the background, or under a dialog.
    if (!c.input.window_active or self.hasDialog() or self.side_page) return;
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

fn updateLocalTyping(self: *Workspace, c: *ui.Context, io: std.Io, room_id: Text, text: Text) void {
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
    if (self.typing_sent_active) c.frameIn(@as(f32, @floatFromInt(self.typing_last_edit_ms + 4_001 - now_ms)) / 1000);
}

fn renderTransferBar(self: *Workspace, c: *ui.Context, io: std.Io, sys: design.System, compact_panel: bool) void {
    const tk = sys.tokens;
    var i: usize = 0;
    while (i < self.transfers.items.len) {
        const transfer = &self.transfers.items[i];
        if (transfer.state == .done or transfer.quiet) {
            i += 1;
            continue;
        }
        ui.key(c, c.print("{s}:{d}", .{ if (compact_panel) "panel-xfer" else "xfer", transfer.id }));
        const box = ui.div(c).row().wFull().px(8).py(5).itemsCenter().gap(8).rounded(sys.radius).bg(tk.surface).border(tk.outline_variant).borderW(1);
        const kind_label = switch (transfer.kind) {
            .upload => sys.t("Uploading"),
            .download => sys.t("Downloading"),
            .thumbnail => sys.t("Loading preview"),
            .save => sys.t("Saving"),
        };
        if (transfer.state == .active) {
            if (self.worker.media.progress(transfer.id)) |prog| {
                var a_buf: [32]u8 = undefined;
                const done_str = MediaFiles.formatBytes(&a_buf, prog.bytes_transferred);
                if (prog.total_bytes) |tot| {
                    var b_buf: [32]u8 = undefined;
                    const tot_str = MediaFiles.formatBytes(&b_buf, tot);
                    const frac: f32 = if (tot > 0) @min(1.0, @as(f32, @floatFromInt(prog.bytes_transferred)) / @as(f32, @floatFromInt(tot))) else 0;
                    const col = ui.div(c).column().grow().gap(3);
                    ui.text(c, c.print("{s} {s} ({s} / {s})", .{ kind_label, transfer.label, done_str, tot_str }), .{ .size = sys.size(.caption), .truncate = .ellipsis });
                    ui.progress(c, frac, .fill);
                    col.end();
                } else {
                    ui.text(c, c.print("{s} {s} ({s})", .{ kind_label, transfer.label, done_str }), .{ .size = sys.size(.caption), .truncate = .ellipsis });
                    ui.spacer(c);
                }
            } else {
                ui.text(c, c.print("{s} {s}...", .{ kind_label, transfer.label }), .{ .size = sys.size(.caption), .truncate = .ellipsis });
                ui.spacer(c);
            }
            if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                _ = self.worker.cancelAction(io, transfer.id);
                c.changed = true;
            }
            box.end();
            i += 1;
        } else {
            const fail_name = if (transfer.failure) |f| sys.tr(f.text()) else if (transfer.state == .canceled) sys.t("canceled") else sys.t("failed");
            ui.text(c, c.print("{s}: {s}", .{ transfer.label, fail_name }), .{ .size = sys.size(.caption), .color = if (transfer.state == .canceled) tk.on_surface_variant else tk.@"error", .truncate = .ellipsis });
            ui.spacer(c);
            if (!compact_panel or transfer.failed_action != null) {
                if (transfer.failed_action) |failed| {
                    if (ui.button(c, sys.t("Retry"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                        if (self.worker.retryAction(failed)) {
                            transfer.failed_action = null;
                            transfer.state = .active;
                            transfer.failure = null;
                            self.clearTransferNotice(transfer.place);
                            c.changed = true;
                        }
                    }
                }
            }
            if (ui.button(c, sys.t("Dismiss"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                self.clearTransferNotice(transfer.place);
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
    room_encrypted: bool,
    m: Inbox.Message,
    body_size: f32,
    grouped: bool,
) void {
    const tk = sys.tokens;
    if (self.message_actions.pinned(m)) {
        ui.key(c, "pinned");
        const mark = ui.div(c).row().itemsCenter().gap(4);
        design.icon(c, .pin, 12, tk.on_surface_variant);
        ui.text(c, sys.t("Pinned"), .{ .size = sys.size(.caption), .weight = .medium, .color = tk.on_surface_variant });
        mark.end();
    }
    const members = if (self.message_actions.env) |env| env.members else &sample_people;
    if (m.redacted) {
        ui.text(c, m.body, .{ .size = body_size, .color = tk.on_surface_variant, .wrap = true });
    } else if (m.poll) |poll| {
        Polls.card(c, sys, m, poll, if (self.message_actions.env != null) &self.message_actions else null);
        if (grouped and m.edited) ui.text(c, self.t("(edited)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    } else if (m.location) |location| {
        Locations.card(c, sys, m, location, if (self.message_actions.env != null) &self.message_actions else null);
        if (grouped and m.edited) ui.text(c, self.t("(edited)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
    } else {
        // Muted until the server has it.
        // The picture says it all, and the card of a file has its name. A caption is something else.
        const says_all = if (m.media) |media| m.sticker or !self.playback.canPlay(m) and std.mem.eql(u8, m.body, media.filename orelse media.body) else false;
        if (!says_all) MessageText.message(c, sys, .{
            .body = m.body,
            .name = Inbox.nameOf(members, m.sender) orelse design.localpart(m.sender),
            .msgtype = m.msgtype,
            .literal = m.literal,
            .rich = m.rich,
            .spoilers = .{ .segments = m.segments, .message = m.event_id orelse m.transaction_id orelse "", .revealed = if (self.message_actions.env != null) &self.message_actions.revealed else null },
        }, .{ .size = body_size, .color = if (m.delivery == .pending) tk.on_surface_variant else null }, 4);
        if (grouped and m.edited) {
            ui.text(c, self.t("(edited)"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
        }
    }
    self.link_previews.view(c, sys, m, room_encrypted);
    if (self.playback.canPlay(m)) {
        if (self.playback.view(c, sys, m)) self.openSaveDialogAndSave(m.media.?.source, m.media.?.filename orelse m.media.?.body);
    } else if (m.media) |media_content| if (m.sticker) self.renderSticker(c, sys, media_content) else self.renderMediaAttachment(c, sys, io, room_id, media_content);
    self.message_actions.pills(c, sys, m);
    if (self.threads.of(m)) |thread| {
        if (ThreadView.summary(c, sys, members, thread)) self.openThread(c, thread.root_id);
    } else if (m.thread_root_id) |root_id| {
        if (threadButton(c, sys, sys.t("View thread"))) self.openThread(c, root_id);
    }
}

fn threadButton(c: *ui.Context, sys: design.System, label: Text) bool {
    const tk = sys.tokens;
    ui.key(c, "msg-thread");
    const box = ui.div(c).row().h(design.space.target_min).px(8).gap(6).itemsCenter().rounded(sys.radius_sm).bg(tk.surface_high).hover(tk.surface_highest).control();
    design.icon(c, .threads, 13, tk.on_surface_variant);
    ui.text(c, label, .{ .size = sys.size(.caption), .weight = .medium });
    box.end();
    ui.access.describe(c, box.index, .{ .role = .button, .label = label });
    return c.interact(box.index, .{ .focusable = true }).clicked;
}

/// The largest side of a sticker.
const sticker_side = 192;

/// A sticker in the place that its size asks for, so nothing moves when it is there.
fn renderSticker(self: *Workspace, c: *ui.Context, sys: design.System, content: matrix.media_events.MediaContent) void {
    var key_buf: [256]u8 = undefined;
    const key = ImageCache.sourceKey(&key_buf, content.source) orelse return;
    const real = self.image_cache.sizeOf(c, key);
    const box = if (real) |size|
        ImageCache.fittedBox(@trunc(size.w), @trunc(size.h), sticker_side, sticker_side)
    else if (content.info != null and content.info.?.w != null and content.info.?.h != null)
        ImageCache.fittedBox(content.info.?.w, content.info.?.h, sticker_side, sticker_side)
    else
        ui.Size{ .w = 128, .h = 128 };
    ui.key(c, "sticker");
    const wrap = ui.div(c).size(box.w, box.h).center().rounded(sys.radius_sm).tooltip(design.clip(content.body), .{});
    defer wrap.end();
    ui.access.describe(c, wrap.index, .{ .role = .image, .label = sys.fmt(c, "Sticker: {s}", .{content.body}) });
    _ = c.interact(wrap.index, .{});
    // As of the last frame. A row that was not in it asks for another one.
    const last = c.rects.get(c.node(wrap.index).id);
    if (last == null) c.frameIn(0);
    const in_view = if (last) |r| r.y < c.size.h and r.y + r.h > 0 else false;
    if (in_view) _ = self.image_cache.get(key);
    if (self.image_cache.draw(c, key, .{ .box = box, .in_view = in_view })) return;
    _ = wrap.bg(sys.tokens.surface_low);
    if (!self.image_cache.contains(key)) {
        if (!in_view) self.forgetFetched(key) else if (sys.chat.auto_pictures and self.hasActiveTransferForKey(key) == null) {
            self.autoFetch(content.source, if (content.info) |info| info.mimetype else null, if (content.info) |info| info.size else null, .{ .key = key }, content.body, ImageCache.max_entry_bytes);
        }
        if (!sys.chat.auto_pictures and self.hasActiveTransferForKey(key) == null) {
            if (ui.button(c, sys.t("Load preview"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                _ = self.requestFetchMedia(content.source, if (content.info) |info| info.mimetype else null, content.body);
                c.changed = true;
            }
            return;
        }
    }
    ui.text(c, content.body, .{ .size = sys.size(.caption), .color = sys.tokens.on_surface_variant, .wrap = true, .text_align = .center });
}

fn renderMediaAttachment(self: *Workspace, c: *ui.Context, sys: design.System, io: std.Io, room_id: Text, content: matrix.media_events.MediaContent) void {
    _ = room_id;
    const tk = sys.tokens;
    var size_buf: [32]u8 = undefined;
    const size_str = MediaFiles.formatBytes(&size_buf, if (content.info) |info| info.size else null);
    const label = content.filename orelse content.body;
    var key_buf: [512]u8 = undefined;
    const is_image = ImageCache.isSupportedImageContent(content);
    const preview = if (is_image) self.image_cache.preview(&key_buf, content, sys.chat.pictureBox(), c.scale) else null;
    const cache_key = if (preview) |p| p.key else null;
    const active_id = if (cache_key) |k| self.hasActiveTransferForKey(k) else null;

    if (is_image) {
        // The picture knows its size better than its sender.
        const drawn = if (cache_key) |k| self.image_cache.sizeOf(c, k) else null;
        const real = if (drawn) |size| ImageCache.wholeSize(size, if (preview.?.smaller != null) content.info else null) else null;
        // The key above is for the whole box, so that no other size loads when the window changes.
        const whole = sys.chat.pictureBox();
        const largest: ui.Size = .{ .w = @min(whole.w, self.column_w), .h = whole.h };
        const box = if (real) |size|
            ImageCache.fittedBox(@trunc(size.w), @trunc(size.h), largest.w, largest.h)
        else
            ImageCache.fittedBox(if (content.info) |info| info.w else null, if (content.info) |info| info.h else null, largest.w, largest.h);
        const wrap = ui.div(c).column().gap(4).maxW(@min(@max(box.w, 220), self.column_w));
        // As of the last frame. A row that was not in it asks for another one.
        const last_rect = c.rects.get(c.node(wrap.index).id);
        if (last_rect == null) c.frameIn(0);
        const in_view = if (last_rect) |r| r.y < c.size.h and r.y + r.h > 0 else false;
        // Messages around the view are drawn too, and do not count as used.
        if (in_view) _ = self.image_cache.get(cache_key.?);
        if (cache_key != null and self.image_cache.contains(cache_key.?)) {
            if (real != null) {
                const picture = PictureViewer.button(c, sys, label);
                _ = self.image_cache.draw(c, cache_key.?, .{ .box = box, .radius = sys.radius_sm, .in_view = in_view });
                picture.end();
                if (c.interact(picture.index, .{ .focusable = true }).clicked) self.openPicture(c, content, cache_key.?);
            } else {
                const fallback = ui.div(c).size(@max(box.w, 140), @max(box.h, 72)).p(6).rounded(sys.radius_sm).bg(tk.surface_low).border(tk.outline_variant).borderW(1).center();
                ui.text(c, sys.t("Cannot show this picture. Save it to open it elsewhere."), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .wrap = true, .text_align = .center });
                fallback.end();
            }
        } else {
            // Room for the button in the place of a small picture.
            const placeholder = ui.div(c).size(@max(box.w, 140), @max(box.h, 72)).rounded(sys.radius_sm).bg(tk.surface_low).border(tk.outline_variant).borderW(1).center().gap(6).column();
            if (!in_view) self.forgetFetched(cache_key.?) else if (sys.chat.auto_pictures and active_id == null) {
                self.autoFetch(content.source, if (content.info) |info| info.mimetype else null, if (content.info) |info| info.size else null, preview.?, label, ImageCache.max_entry_bytes);
            }
            design.icon(c, .image, 20, tk.on_surface_variant);
            if (active_id) |tid| {
                if (self.worker.media.progress(tid)) |prog| {
                    var p_buf: [32]u8 = undefined;
                    ui.text(c, c.print("{s}", .{MediaFiles.formatBytes(&p_buf, prog.bytes_transferred)}), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                } else {
                    ui.text(c, sys.t("Loading preview…"), .{ .size = sys.size(.caption), .color = tk.on_surface_variant });
                }
                if (ui.button(c, sys.t("Cancel"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                    _ = self.worker.cancelAction(io, tid);
                    c.changed = true;
                }
            } else {
                if (ui.button(c, sys.t("Load preview"), .{ .variant = .ghost, .size = sys.size(.caption), .focusable = true }).clicked) {
                    self.requestPreview(c, sys, content);
                    c.changed = true;
                }
            }
            placeholder.end();
        }
        const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
        ui.text(c, c.print("{s} · {s}", .{ label, size_str }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
        ui.spacer(c);
        if (design.iconButton(c, "media-save", .download, false, sys, sys.t("Save as…"))) {
            self.openSaveDialogAndSave(content.source, label);
            c.changed = true;
        }
        foot.end();
        wrap.end();
        return;
    }

    const kind_icon: design.Icon = if (content.msgtype == .image or content.msgtype == .video) .image else .file_text;
    const card = ui.div(c).row().wFull().maxW(380).p(8).gap(10).itemsCenter().rounded(sys.radius).bg(tk.surface_low).border(tk.outline_variant).borderW(1);
    const ico = ui.div(c).size(30, 30).rounded(sys.radius_sm).bg(tk.surface_high).center();
    design.icon(c, kind_icon, 15, tk.on_surface_variant);
    ico.end();
    const meta = ui.div(c).column().grow().gap(2);
    ui.text(c, label, .{ .size = sys.size(.label), .weight = .semibold, .truncate = .ellipsis });
    ui.text(c, c.print("{s} · {s}", .{ MediaFiles.typeLabel(c, sys, content), size_str }), .{ .size = sys.size(.caption), .color = tk.on_surface_variant, .truncate = .ellipsis });
    meta.end();
    if (design.iconButton(c, "media-save", .download, false, sys, sys.t("Save as…"))) {
        self.openSaveDialogAndSave(content.source, label);
        c.changed = true;
    }
    card.end();
}

fn sampleTopic(id: Text) ?Text {
    if (std.mem.eql(u8, id, "design")) return "How Zatrix looks and works";
    if (std.mem.eql(u8, id, "dev")) return "Work on the client";
    if (std.mem.eql(u8, id, "m")) return "Direct conversation";
    if (std.mem.eql(u8, id, "general")) return "Everything else";
    if (std.mem.eql(u8, id, "docs")) return "Guides and release notes";
    return null;
}

fn sampleSubtitle(id: Text) ?Text {
    if (std.mem.eql(u8, id, "design")) return "Compare both versions at review";
    if (std.mem.eql(u8, id, "dev")) return "Try it in the preview";
    if (std.mem.eql(u8, id, "m")) return "Sent the layout spec";
    if (std.mem.eql(u8, id, "general")) return "The new plan is up";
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
    .{ .id = "m", .title = "Morgan", .direct_user = "@morgan:example.org", .notification_count = 2 },
    .{ .id = "general", .title = "General" },
    .{ .id = "docs", .title = "Documentation" },
};
const sample_spaces = [_]Inbox.Space{
    .{ .id = "core", .title = "Zatrix Core", .reachable = &.{ "design", "dev", "m", "general", "docs" } },
};
const sample_people = [_]Inbox.RoomMember{
    .{ .user_id = "@morgan:example.org", .display_name = "Morgan" },
    .{ .user_id = "@alex:example.org", .display_name = "Alex" },
    .{ .user_id = "@sam:example.org", .display_name = "Sam" },
};
const sample_messages = [_]Inbox.Message{
    .{ .event_id = "$s1", .sender = "@morgan:example.org", .time = "23:52", .timestamp_ms = 1_700_005_920_000, .body = "I put the first set of sketches in the design room." },
    .{ .event_id = "$s2", .sender = "@morgan:example.org", .time = "23:54", .timestamp_ms = 1_700_006_040_000, .body = "They follow the notes from yesterday." },
    .{ .event_id = "$s3", .sender = "@alex:example.org", .time = "00:06", .timestamp_ms = 1_700_006_760_000, .body = "The narrow layout looks good.\nCan we keep the room search visible when the window gets smaller?" },
    .{ .event_id = "$s4", .sender = "@morgan:example.org", .time = "00:08", .timestamp_ms = 1_700_006_880_000, .body = "Yes. The room list gets its own view on small screens." },
    .{ .event_id = "$s5", .sender = "@sam:example.org", .time = "00:21", .timestamp_ms = 1_700_007_660_000, .body = "I tried the Paper theme this morning. It works well in daylight and high-contrast rooms." },
    .{ .event_id = "$s6", .sender = "@alex:example.org", .time = "00:32", .timestamp_ms = 1_700_008_320_000, .body = "Let's compare both versions at the next design review." },
};

test {
    _ = ImageCache;
}

test "an unread failure waits in its room, and no success there takes its place" {
    var ws: Workspace = .{};
    defer ws.deinit(std.testing.io);
    ws.selected = try gpa.dupe(u8, "!b:test");
    ws.setNotice(.ofRoom("!a:test"), .failed, "Could not send invitation.");
    // It holds nothing back in another place.
    ws.setNotice(ws.roomPlace(), .done, "File saved");
    try std.testing.expectEqualStrings("File saved", ws.noticeAt(ws.roomPlace()).?);
    ws.setNotice(.spaces, .failed, "Could not send the request.");
    ws.setNotice(.ofRoom("!a:test"), .done, "Joined room");
    try std.testing.expectEqualStrings("Could not send invitation.", ws.noticeAt(.ofRoom("!a:test")).?);
    // It was read.
    ws.setNotice(.ofRoom("!a:test"), .done, "Joined room");
    try std.testing.expectEqualStrings("Joined room", ws.noticeAt(.ofRoom("!a:test")).?);
    // Each frame does this for the place that is open.
    ws.recallFailure(.spaces);
    try std.testing.expectEqualStrings("Could not send the request.", ws.noticeAt(.spaces).?);
    try std.testing.expectEqual(null, ws.noticeAt(.settings));
}

test "timeline keeps anchored message steady when an above-viewport message expands" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [24]Inbox.Message = undefined,
        expanded: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            if (self.expanded) {
                self.messages[9].body = "Expanded multiline media preview placeholder.\nLine 2 with extra details about the attachment.\nLine 3 describing dimensions and layout metrics.\nLine 4 confirming anchor preservation.\nLine 5 keeping the reading position steady.\nLine 6 preventing any viewport jump.\nLine 7 testing variable height growth.\nLine 8 ending the expanded block.";
            } else {
                self.messages[9].body = "Short placeholder";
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
            .body = if (i == 9) "Short placeholder" else if (i == 12) "Anchor message body" else "Row content for scrolling",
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

    rs.list.scrollToIndex(&tester.ctx, 12, 80);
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
    try std.testing.expect(rs.list.top() != null);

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
    // Once over the long texts, or their heights would be guesses.
    for ([_]usize{ 0, 4, 8, 16 }) |index| {
        rs.list.scrollToIndex(&tester.ctx, index, 40);
        tester.settle(0.2);
    }
    tester.settle(0.2);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));

    scene.count = 28;
    tester.ctx.changed = true;
    tester.settle(0.2);
    try std.testing.expect(rs.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));
    const anchor_before = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    const scroll_before_widen = ui.scrollOffset(&tester.ctx, scroll_id, .y);

    tester.resize(980, 360);
    tester.settle(0.2);
    try std.testing.expect(!rs.following);
    try std.testing.expect(!ui.scrollAtEnd(&tester.ctx, scroll_id));
    try std.testing.expect(rs.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (2 new)"));
    const anchor_after = tester.findText("Clamp anchor target") orelse return error.TextNotFound;
    try std.testing.expect(@abs(anchor_after.y - anchor_before.y) <= 2.0);
    // The texts above did get so much shorter that the old offset is past the end.
    for ([_]usize{ 0, 4, 8 }) |index| {
        rs.list.scrollToIndex(&tester.ctx, index, 40);
        tester.settle(0.2);
    }
    try std.testing.expect(ui.scrollMax(&tester.ctx, scroll_id) < scroll_before_widen);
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
    try std.testing.expect(rs.rows.unreadRow() != null);
    try std.testing.expect(tester.hasText("Jump to latest (1 new)"));
    // The line shows once the end is near.
    rs.list.scrollToIndex(&tester.ctx, 19, 0);
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("New messages"));
}

test "anchor compensation preserves concurrent user wheel input during above-viewport height change" {
    const Scene = struct {
        ws: Workspace = .{},
        messages: [24]Inbox.Message = undefined,
        expanded: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            self.messages[7].body = if (self.expanded)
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
            .body = if (i == 7) "Short" else if (i == 12) "Wheel grow anchor" else "Row content",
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
    rs.list.scrollToIndex(&tester.ctx, 12, 80);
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
