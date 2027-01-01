//! One request of the UI to `Inbox.Worker` beyond queued text messages. It runs off the UI thread
//! and returns through `Worker.takeCompletedActions` with its outcome.
const std = @import("std");
const i18n = @import("../i18n.zig");
const matrix = @import("matrix");
const session_mod = @import("../session.zig");
const Crypto = @import("Crypto.zig");
const Recorder = @import("../Recorder.zig");
pub const Relations = @import("Relations.zig");
const EventSource = @import("EventSource.zig");
const Locations = @import("Locations.zig");
const PushRules = @import("PushRules.zig");
const Moderation = @import("Moderation.zig");
const Search = @import("Search.zig");
const LinkPreview = @import("LinkPreview.zig");
const Direct = @import("Direct.zig");
const SpaceChildren = @import("SpaceChildren.zig");
const ElementSections = @import("ElementSections.zig");
const Ignored = @import("Ignored.zig");
const Devices = @import("Devices.zig");
pub const Account = @import("Account.zig");
const Presence = @import("Presence.zig");
const PackChange = @import("PackChange.zig");
const CallSignaling = @import("CallSignaling.zig");
const RtcSession = @import("../calls/RtcSession.zig");
const Action = @This();
const Text = []const u8;

id: u64,
/// Owns the request and the outcome. Wiped when freed.
arena: std.heap.ArenaAllocator,
request: Request,
/// Set once the action is returned by `Worker.takeCompletedActions`.
outcome: ?Outcome = null,

pub const Request = union(enum) {
    create_room: CreateRoom,
    join_room: matrix.rooms.JoinRequest,
    leave_room: struct { room_id: Text, reason: ?Text = null },
    invite_user: matrix.rooms.InviteRequest,
    /// Creates a direct chat and invites the user. Repeating it creates another one.
    start_direct: Direct.Start,
    /// Accepts an invite to a direct chat.
    join_direct: struct { room_id: Text, user_id: Text },
    /// Looks for a name or ID in the directory of the homeserver.
    search_people: Text,
    set_typing: matrix.rooms.Typing,
    send_receipt: matrix.rooms.Receipt,
    set_read_markers: matrix.rooms.ReadMarkers,
    /// JSON object of a sync filter.
    upload_filter: Text,
    backfill_room: struct { room_id: Text },
    knock_room: matrix.rooms.KnockRequest,
    /// One page of the rooms below a space, joined or not.
    space_hierarchy: struct { room_id: Text, from: ?Text = null },
    /// One page of the published room list of `server`, or of the homeserver.
    public_rooms: PublicRooms,
    set_room_notifications: struct { room_id: Text, mode: PushRules.Mode },
    /// Tags a room or a Space, or takes the tag away. Other clients show it too.
    set_tag: SetTag,
    /// Makes, renames or deletes one of the user's own sections, for Element too.
    change_section: ElementSections.Change,
    /// Lists the room as a direct chat with the user, or as none if that is null.
    mark_direct: Direct.Mark,
    /// Marks the room as unread for the user on all devices, or takes that back.
    set_marked_unread: struct { room_id: Text, unread: bool },
    /// Replaces the room with a new one of another version. The answer is its ID.
    upgrade_room: struct { room_id: Text, version: Text },
    /// Hides what a user writes, on all devices of the account.
    set_ignored_user: Ignored.Change,
    /// Counts one more use of an emoji, for the ones to offer first on all devices.
    use_emoji: Text,
    /// Adds, changes or removes one image of a pack of emojis and stickers, or names the pack.
    change_pack: PackChange,
    /// Turns a room or Space's pack of emojis and stickers on or off in all rooms (`m.image_pack.rooms`).
    set_pack_global: struct { room_id: Text, state_key: Text, enabled: bool },
    /// Lists a room in a Space, or takes it out. The room itself does not change.
    link_child: struct { space_id: Text, room_id: Text, linked: bool },
    /// Changes the places of rooms in a Space, or which of them it suggests. The rest of each entry stays.
    update_space_children: SpaceChildren.Update,
    /// What the moderation panel shows. Only changes the next room snapshot.
    focus_moderation: Moderation.Focus,
    /// Counts what a user wrote, in the history on this device.
    count_messages: Moderation.CountMessages,
    kick_user: matrix.rooms.ModerationRequest,
    ban_user: matrix.rooms.ModerationRequest,
    unban_user: matrix.rooms.ModerationRequest,
    /// Gives someone the role of that level, or takes it away. The highest of theirs is their power level.
    set_role: struct { room_id: Text, user_id: Text, level: i64, on: bool = true },
    /// Names a power level of the room, for the clients that show it.
    describe_role: struct { room_id: Text, level: i64, name: Text, color: ?u24 = null, icon: ?Moderation.RoleIcon = null },
    forget_role: struct { room_id: Text, level: i64 },
    set_room_name: struct { room_id: Text, name: Text },
    set_room_topic: struct { room_id: Text, topic: Text },
    /// Uploads a local picture and makes it the one of the room. It is never encrypted, whatever the room is.
    set_room_avatar: struct { room_id: Text, path: Text },
    remove_room_avatar: struct { room_id: Text },
    /// Adds the event to the pinned messages of the room, or takes it away.
    pin_message: struct { room_id: Text, event_id: Text, pinned: bool },
    set_join_rule: struct {
        room_id: Text,
        rule: Moderation.Access,
        /// Whose members may join, for `.spaces`.
        spaces: []const Text = &.{},
    },
    set_history_visibility: struct { room_id: Text, visibility: Moderation.History },
    set_guest_access: struct { room_id: Text, can_join: bool },
    /// Cannot be undone. Does nothing in a room that is encrypted already.
    enable_encryption: struct { room_id: Text },
    /// Changes only these levels, and keeps the rest of what the server has.
    set_power_levels: struct { room_id: Text, changes: []const Moderation.LevelChange },
    /// The main address, whole or only its name. Empty for none. The server must be the own one.
    set_room_address: struct { room_id: Text, address: Text },
    /// One page of the server search.
    search_server: Search.Server,
    /// One page of the search of cached encrypted history.
    search_history: Search.History,

    cross_signing_status,
    /// `fetch` asks the server for the keys of the user first, so that a null identity is proven.
    user_identity: struct { user_id: Text, fetch: bool = false },
    user_devices: struct { user_id: Text },
    set_device_trust: struct { user_id: Text, device_id: Text, trust: Crypto.LocalTrust },
    set_user_trust: struct { user_id: Text, trust: Crypto.UserTrust },
    bootstrap_cross_signing: Crypto.Bootstrap,
    /// Asks a device over to-device messages. Null asks every other device of the own account, and other users need a device or a room.
    request_verification: struct { user_id: Text, device_id: ?Text = null },
    request_room_verification: struct { user_id: Text, room_id: Text },
    verification_action: struct { user_id: Text, flow_id: Text, action: Crypto.VerificationAction },
    /// The code that the other device of a `ready` flow can scan.
    verification_qr: struct { user_id: Text, flow_id: Text },
    /// The bytes of a code that the other device shows.
    scan_verification_qr: struct { user_id: Text, flow_id: Text, payload: Text },
    backup_status,
    enable_backup: Crypto.EnableBackup,
    back_up_room_keys,
    disable_backup,
    recover: struct { recovery_key: Text },
    /// The keys of the identity and of the backup, for a new device of the user.
    export_secrets,
    /// Those that the other device sent with a sign-in by QR code.
    import_secrets: matrix.qr_login.Secrets,
    export_room_keys: struct { path: Text, passphrase: Text, room_id: ?Text = null },
    import_room_keys: struct { path: Text, passphrase: Text },
    /// Writes a new file that only the user can read, and never replaces one.
    save_recovery_key: struct { path: Text, recovery_key: Text },

    /// The devices of the account as the server lists them, without a word about their keys.
    list_server_devices,
    /// Whether devices are removed here or on a page of the account.
    find_account,
    /// Other users can see the name.
    rename_device: struct { device_id: Text, name: Text },
    remove_devices: Devices.Remove,
    /// Whether the account has this device. Any failure means that nobody knows.
    device_exists: struct { device_id: Text },
    change_password: Account.ChangePassword,
    /// Cannot be undone, and ends the session.
    deactivate_account: Account.Deactivate,
    /// The email addresses and phone numbers of the account.
    list_contacts,
    prove_contact: Account.ProveContact,
    add_contact: Account.AddContact,
    remove_contact: Account.RemoveContact,

    /// Whether a user is online, for one that no sync told about.
    get_presence: struct { user_id: Text },
    /// How others see the user. The syncs that follow keep it so.
    set_presence: Presence.Set,

    fetch_media: struct {
        source: matrix.media_events.Source,
        content_type: ?Text = null,
        max_bytes: u64 = @import("Media.zig").max_fetch_bytes,
        /// Set if a smaller version will do. The whole picture comes if there is none that can be used.
        smaller: ?Smaller = null,
        /// A sound to play, which is no picture to convert or keep.
        for_player: bool = false,
        /// As in `Thumbnail`.
        local: bool = false,
    },
    fetch_thumbnail: Thumbnail,
    /// Asks the homeserver what a linked page is about.
    link_preview: struct { url: Text },
    save_media: struct { source: matrix.media_events.Source, path: Text, overwrite: bool = false },
    send_media: SendMedia,
    send_relation: SendRelation,
    start_live_location: Locations.Start,
    /// Ends all that the user shares live in the room.
    stop_live_location: struct { room_id: Text },
    redact_event: RedactEvent,
    /// An event of a call. Goes before everything that waits.
    send_call: CallSignaling.Send,
    /// Credentials for a relay of calls.
    get_turn,
    /// One request of the call of a room. Only `Worker.submitRtc` makes it.
    rtc_task: struct { id: u64, job: RtcSession.Task.Job },
    /// The stored JSON of an event, without keys.
    event_source: struct { room_id: Text, event_id: Text, position: i64 },
    /// Tells the administrators of the homeserver about a message or a user.
    report_event: struct { room_id: Text, event_id: Text, reason: ?Text = null },
    report_user: struct { user_id: Text, reason: ?Text = null },

    /// The profile of the account, as the server has it.
    own_profile,
    /// Empty for none.
    set_display_name: Text,
    /// Uploads a local picture and shows it to everyone.
    set_avatar: struct { path: Text },
    remove_avatar,

    /// Transfers run beside the sync loop, and everything else runs inside the work step.
    pub fn isTransfer(self: Request) bool {
        return switch (self) {
            .fetch_media, .fetch_thumbnail, .link_preview, .save_media, .set_avatar, .set_room_avatar => true,
            .send_media => |media| media.uploaded == null,
            .change_pack => |change| change.edit == .add,
            else => false,
        };
    }

    /// Needs no server, so it also runs while offline.
    pub fn isLocal(self: Request) bool {
        return switch (self) {
            .cross_signing_status, .user_devices, .verification_qr, .export_secrets, .export_room_keys, .import_room_keys, .disable_backup, .save_recovery_key, .search_history, .focus_moderation, .count_messages, .event_source => true,
            .user_identity => |r| !r.fetch,
            else => false,
        };
    }
};

pub const SetTag = struct {
    room_id: Text,
    /// Its full name, like `m.favourite` or `u.work`.
    tag: Text,
    on: bool,
    /// Its place among the rooms with the tag, from 0 to 1.
    order: ?f64 = null,
};

pub const CreateRoom = struct {
    options: matrix.rooms.CreateRequest = .{},
    /// Enables encryption in the initial state, so no message can precede it.
    encrypted: bool = false,
};

pub const PublicRooms = struct {
    search_term: ?Text = null,
    server: ?Text = null,
    since: ?Text = null,
};

/// A room as a directory describes it. Every text is unproven and unbounded server text.
pub const DirectoryRoom = struct {
    id: Text,
    name: ?Text = null,
    topic: ?Text = null,
    alias: ?Text = null,
    members: u64 = 0,
    join_rule: matrix.community_events.JoinRule = .public,
    is_space: bool = false,
    /// Its purpose is a call.
    is_call: bool = false,
    avatar_url: ?Text = null,
    /// False does not prove that the room is unencrypted.
    encrypted: bool = false,
    /// Servers to join through. A hierarchy lists them in `Directory.links` instead.
    via: []const Text = &.{},
};

/// What a space says about one of its children. The child can be on a later page.
pub const Link = struct {
    space_id: Text,
    room_id: Text,
    via: []const Text,
    order: ?Text = null,
    suggested: bool = false,
};

pub const Directory = struct {
    rooms: []const DirectoryRoom,
    links: []const Link = &.{},
    /// Null when no rooms follow. A page can be empty while it is set.
    next_batch: ?Text = null,
};

pub const Smaller = struct {
    /// The box to fill, in pixels.
    width: u32,
    height: u32,
    /// From the event of an encrypted picture, which the server cannot scale.
    file: ?matrix.encrypted_media.EncryptedFile = null,
};

pub const Thumbnail = struct {
    content: matrix.media_events.MediaContent,
    width: u32,
    height: u32,
    method: matrix.media.ThumbnailMethod = .scale,
    /// Asks for `Outcome.still`, with neither side longer than this.
    still: ?u32 = null,
    /// Only looks at the disk, which needs no session that the server knows. A miss fails as offline.
    local: bool = false,
};

pub const SendMedia = struct {
    room_id: Text,
    /// Local file to upload. Only the name where `bytes` has the content.
    path: Text,
    /// Content that is in no file and must not get into one, as a pasted picture.
    bytes: ?Text = null,
    msgtype: matrix.media_events.MediaMsgType = .file,
    /// Empty if it is not known.
    content_type: Text = "application/octet-stream",
    /// Known without the file only for a sticker.
    size: ?u64 = null,
    caption: ?Text = null,
    /// Users to notify besides those whose IDs are in the caption.
    mentions: []const Text = &.{},
    width: ?u64 = null,
    height: ?u64 = null,
    duration_ms: ?u64 = null,
    /// A PNG to show before a video is loaded.
    cover: ?Text = null,
    /// Makes a sound a voice message.
    waveform: ?Recorder.Waveform = null,
    /// Sends the picture at this `mxc:` address as a sticker. There is no `path` then.
    sticker: ?Text = null,
    /// Set by the worker once the file is uploaded. A retried action then sends only the event.
    uploaded: ?matrix.media_events.MediaContent = null,
    transaction_id: [32]u8 = @splat('0'),
};

/// A reply, edit, reaction, thread message or poll event.
// ponytail: these and redactions live only in memory, so a restart drops an unsent one. The SDK
// outbox stores only plain text: queue them there once it takes event content.
pub const SendRelation = struct {
    room_id: Text,
    kind: Relations.Kind,
    /// Empty for reactions, polls and places.
    body: Text = "",
    /// What the body looks like, if the sender knows more than its Markdown says.
    html: ?Text = null,
    /// Users to notify besides those whose IDs are in the body, as the members of a role.
    mentions: []const Text = &.{},
    /// Set by the worker. A retried action keeps it, so the server drops a duplicate.
    transaction_id: ?[32]u8 = null,
};

pub const RedactEvent = struct {
    room_id: Text,
    event_id: Text,
    /// As in `SendRelation`.
    transaction_id: ?[32]u8 = null,
};

pub const Outcome = union(enum) {
    done,
    room_id: Text,
    filter_id: Text,
    directory: Directory,
    people: []const Direct.Person,
    search_page: Search.Page,
    history_page: Search.HistoryPage,
    activity: Moderation.Activity,
    profile: struct { display_name: ?Text = null, avatar_url: ?Text = null },
    backfilled: struct {
        saved: usize,
        /// The room has another gap that can be fetched with the same request.
        more: bool,
    },
    cross_signing: Crypto.CrossSigningStatus,
    /// Null while the user has no known cross-signing identity.
    identity: ?Crypto.UserIdentity,
    devices: []const Crypto.Device,
    server_devices: []const matrix.devices.Device,
    exists: bool,
    account: Devices.Account,
    /// Nothing was removed or changed yet. Repeat the request with `auth`.
    challenge: Devices.Challenge,
    /// The account is gone, and the session with it.
    deactivated: matrix.account.UnbindResult,
    contacts: []const matrix.account.ThreePid,
    /// The server sent its message.
    validation: Account.Validation,
    presence: matrix.presence.Status,
    /// Repeat the request with the account password.
    password_required: struct { wrong_password: bool },
    /// The server asks for a login stage other than the password.
    unsupported_uia,
    verification: struct { flow_id: Text },
    /// Lets whoever has it confirm the verification.
    qr_payload: Text,
    /// They give access to all encrypted messages of the account.
    login_secrets: matrix.qr_login.Secrets,
    backup: Crypto.BackupStatus,
    backup_enabled: struct {
        version: Text,
        /// New recovery key. Show it once and free the action: it is not stored anywhere.
        recovery_key: ?Text,
    },
    /// Another client set up a backup. Recover it, or enable with `replace`.
    backup_exists,
    /// The account has secret storage. Pass its recovery key, or enable with `replace`.
    secret_storage_exists,
    no_backup,
    no_secret_storage,
    recovered: Crypto.Recovered,
    imported: Crypto.ImportResult,
    media: struct { bytes: Text, content_type: ?Text },
    /// Premultiplied BGRA of the first frame.
    still: struct { bgra: Text, width: u32, height: u32 },
    /// Null if the server knows nothing about the page.
    link_preview: ?LinkPreview.Preview,
    source: EventSource,
    turn: CallSignaling.Turn,
    /// Can hold a token, and is not in the arena. Whoever takes it sets `outcome` to null.
    rtc: RtcSession.Result,
    sent: struct { event_id: Text },
    failed: Failure,
};

/// A failure without server text, tokens or message content, safe to show and log.
pub const Failure = struct {
    kind: Kind,
    status: ?u16 = null,
    /// How long the server asked to wait.
    retry_after_ms: ?u64 = null,
    /// Repeating the same request can succeed.
    retryable: bool = false,
    /// A token refresh can fix it.
    refreshable: bool = false,
    /// The server no longer accepts the session.
    session_ended: bool = false,

    pub const Kind = enum {
        invalid_request,
        offline,
        canceled,
        network,
        unauthorized,
        forbidden,
        not_found,
        rate_limited,
        server,
        invalid_response,
        too_large,
        storage,
        /// This build has no encryption support.
        crypto_disabled,
        /// The crypto store is not open. See `Crypto.Status`.
        crypto_unavailable,
        crypto,
        /// The room is encrypted, and plaintext is never sent to it.
        encrypted_room,
        /// The server did not confirm whether the room is encrypted.
        encryption_unknown,
        /// The verification is unknown or out of order, or another device holds the cross-signing identity.
        invalid_state,
        /// The keys in a scanned code are not those that this device knows.
        key_mismatch,
        /// The live share was stopped or replaced, or its time is over.
        share_over,
        /// The room has no usable `m.room.power_levels` to change.
        unusable_power_levels,
        wrong_recovery_key,
        hash_mismatch,
        file,
        file_exists,
        address_taken,
        /// The pack has another image with the name.
        name_taken,
        /// The list of images is as long as the server allows.
        pack_full,
        /// The server refused a new password.
        weak_password,
        /// Another account has the email address or phone number.
        contact_in_use,
        contact_denied,
        /// The user did not do yet what the message to the address says.
        contact_unproven,
        wrong_code,
        no_thumbnail,
        internal,

        /// The rest of a sentence like "Could not rename the room: ".
        pub fn text(self: Kind) Text {
            return switch (self) {
                .invalid_request => i18n.mark("the server did not understand it"),
                .offline => i18n.mark("you are offline"),
                .canceled => "canceled",
                .network => i18n.mark("no connection"),
                .unauthorized => i18n.mark("you are not signed in"),
                .forbidden => i18n.mark("not allowed"),
                .not_found => i18n.mark("not found"),
                .rate_limited => i18n.mark("too many requests"),
                .server => i18n.mark("server error"),
                .invalid_response => i18n.mark("the server sent an unusable answer"),
                .too_large => i18n.mark("too large"),
                .storage => i18n.mark("storage error"),
                .address_taken => i18n.mark("another room has this address"),
                .name_taken => i18n.mark("another picture has this name"),
                .pack_full => i18n.mark("the pack is full"),
                .weak_password => i18n.mark("the password is too weak"),
                .contact_in_use => i18n.mark("an account has it already"),
                .contact_denied => i18n.mark("the server does not accept it"),
                .contact_unproven => i18n.mark("it is not confirmed yet"),
                .wrong_code => i18n.mark("the code is wrong or too old"),
                .crypto_disabled => i18n.mark("this build has no encryption"),
                .crypto_unavailable => i18n.mark("the encryption keys are not open"),
                .crypto => i18n.mark("encryption error"),
                .encrypted_room => i18n.mark("the room is encrypted"),
                .encryption_unknown => i18n.mark("the server did not say if the room is encrypted"),
                .invalid_state => i18n.mark("not possible right now"),
                .key_mismatch => i18n.mark("the keys in the code are not the right ones"),
                .share_over => i18n.mark("this share is over"),
                .unusable_power_levels => i18n.mark("the permissions of the room cannot be read"),
                .wrong_recovery_key => i18n.mark("wrong recovery key"),
                .hash_mismatch => i18n.mark("the file is damaged"),
                .file => i18n.mark("the file cannot be read or written"),
                .file_exists => i18n.mark("the file is there already"),
                .no_thumbnail => i18n.mark("no preview"),
                .internal => i18n.mark("internal error"),
            };
        }
    };

    /// Converts a failure union of `matrix` or `matrix_crypto`.
    pub fn from(reason: anytype, io: std.Io) Failure {
        return switch (reason) {
            inline else => |payload, tag| convert(@tagName(tag), payload, io),
        };
    }

    fn convert(comptime name: []const u8, payload: anytype, io: std.Io) Failure {
        const eql = std.mem.eql;
        if (comptime eql(u8, name, "matrix_error")) {
            const code = payload.value.errcode;
            var out = fromStatus(payload.value.status, payload.retry_after, io);
            if (out.retry_after_ms == null) out.retry_after_ms = payload.value.retry_after_ms;
            if (eql(u8, code, "M_LIMIT_EXCEEDED")) out.kind = .rate_limited;
            out.refreshable = session_mod.isRefreshableMatrixError(payload);
            out.session_ended = session_mod.isInvalidSessionMatrixError(payload);
            if (out.session_ended) out.kind = .unauthorized;
            return out;
        }
        if (comptime eql(u8, name, "http_status")) {
            return fromStatus(payload.status, payload.retry_after, io);
        }
        if (comptime eql(u8, name, "transport")) return .{ .kind = .network, .retryable = true };
        if (comptime eql(u8, name, "flush")) return from(payload.reason, io);
        if (comptime eql(u8, name, "http")) return from(payload, io);
        if (comptime eql(u8, name, "encryption_check")) {
            var out = from(payload, io);
            if (!out.session_ended and out.kind != .network) out.kind = .encryption_unknown;
            return out;
        }
        const map = .{
            .{ "response_too_large", Kind.too_large },
            .{ "file_too_large", Kind.too_large },
            .{ "hash_mismatch", Kind.hash_mismatch },
            .{ "read_failed", Kind.file },
            .{ "unexpected_end_of_stream", Kind.file },
            .{ "write_failed", Kind.file },
            .{ "encrypted_room", Kind.encrypted_room },
            .{ "wrong_recovery_key", Kind.wrong_recovery_key },
            .{ "session_mismatch", Kind.crypto },
            .{ "invalid_membership", Kind.forbidden },
            .{ "not_joined", Kind.forbidden },
            .{ "unsupported_request", Kind.crypto },
            .{ "signatures_rejected", Kind.crypto },
            .{ "unsupported_secret_storage", Kind.crypto },
            .{ "invalid_secret", Kind.crypto },
            .{ "not_encrypted", Kind.encryption_unknown },
            .{ "unsupported_encryption", Kind.crypto },
        };
        inline for (map) |entry| if (comptime eql(u8, name, entry[0])) return .{ .kind = entry[1] };
        if (comptime eql(u8, name, "invalid_access_token")) return .{ .kind = .unauthorized, .session_ended = true };
        if (comptime std.mem.endsWith(u8, name, "_response")) return .{ .kind = .invalid_response, .retryable = true };
        return .{ .kind = .invalid_request };
    }

    pub fn fromStatus(status: u16, retry_after: ?Text, io: std.Io) Failure {
        const unauthorized = status == 401;
        return .{
            .kind = switch (status) {
                401 => .unauthorized,
                403 => .forbidden,
                404 => .not_found,
                413 => .too_large,
                429 => .rate_limited,
                500...599 => .server,
                else => .invalid_request,
            },
            .status = status,
            .retry_after_ms = if (retry_after) |value| matrix.RetryPolicy.parseRetryAfterMs(value, std.Io.Clock.real.now(io).toMilliseconds()) else null,
            .retryable = matrix.Outbox.classifyHttpStatus(status) == .retryable,
            .refreshable = unauthorized,
            .session_ended = unauthorized,
        };
    }

    /// Converts a Zig error of an SDK call.
    pub fn fromError(err: anyerror) Failure {
        return switch (err) {
            error.Canceled => .{ .kind = .canceled, .retryable = true },
            error.ConcurrencyUnavailable, error.OutOfMemory => .{ .kind = .internal, .retryable = true },
            else => .{ .kind = .crypto },
        };
    }
};

/// Copies `request`, so the caller keeps its slices.
pub fn init(id: u64, request: Request) error{OutOfMemory}!Action {
    var arena: std.heap.ArenaAllocator = .init(session_mod.zeroing_gpa);
    errdefer arena.deinit();
    const copy = try clone(arena.allocator(), request);
    return .{ .id = id, .arena = arena, .request = copy };
}

pub fn deinit(self: *Action) void {
    if (self.outcome) |*outcome| if (outcome.* == .rtc) outcome.rtc.deinit(std.heap.c_allocator);
    self.arena.deinit();
    self.* = undefined;
}

pub fn fail(self: *Action, kind: Failure.Kind) void {
    self.outcome = .{ .failed = .{ .kind = kind, .retryable = kind == .offline or kind == .canceled } };
}

/// Secrets that the request carries. They live in this action's arena.
fn secrets(self: *const Action) [4]?Text {
    return .{ switch (self.request) {
        .bootstrap_cross_signing => |r| r.password,
        .enable_backup => |r| r.recovery_key,
        .recover => |r| r.recovery_key,
        .save_recovery_key => |r| r.recovery_key,
        inline .export_room_keys, .import_room_keys => |r| r.passphrase,
        .change_password => |r| r.new_password,
        .scan_verification_qr => |r| r.payload,
        .prove_contact => |r| r.client_secret,
        .add_contact => |r| r.validation.client_secret,
        .import_secrets => |r| r.master_key,
        else => null,
    }, switch (self.request) {
        inline .remove_devices, .change_password, .deactivate_account, .add_contact => |r| if (r.auth) |auth| Devices.password(auth) else null,
        .import_secrets => |r| r.self_signing_key,
        else => null,
    }, switch (self.request) {
        .add_contact => |r| r.code,
        .import_secrets => |r| r.user_signing_key,
        else => null,
    }, switch (self.request) {
        .add_contact => |r| r.validation.sid,
        .import_secrets => |r| if (r.backup) |backup| backup.key else null,
        else => null,
    } };
}

/// Wipes passwords, passphrases, recovery keys and codes as soon as they were used.
pub fn wipeSecrets(self: *Action) void {
    for (self.secrets()) |secret| if (secret) |bytes| std.crypto.secureZero(u8, @constCast(bytes));
}

pub fn hasSecrets(self: *const Action) bool {
    for (self.secrets()) |secret| if (secret != null) return true;
    return false;
}

/// Deep copy of plain data: slices, optionals, structs and tagged unions.
pub fn clone(a: std.mem.Allocator, value: anytype) error{OutOfMemory}!@TypeOf(value) {
    const T = @TypeOf(value);
    // It moves with its arena instead.
    if (T == RtcSession.Task.Job) unreachable;
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            const copy = try a.alloc(pointer.child, value.len);
            for (copy, value) |*to, from| to.* = if (pointer.child == u8) from else try clone(a, from);
            return copy;
        },
        .optional => return if (value) |inner| try clone(a, inner) else null,
        .@"struct" => |info| {
            var copy: T = undefined;
            inline for (info.field_names) |name| @field(copy, name) = try clone(a, @field(value, name));
            return copy;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try clone(a, payload)),
        },
        else => return value,
    }
}

test "cloned requests own their slices and wipe their secrets" {
    var key = "recovery key".*;
    var action = try init(1, .{ .recover = .{ .recovery_key = &key } });
    defer action.deinit();
    @memset(&key, 'x');
    try std.testing.expectEqualStrings("recovery key", action.request.recover.recovery_key);
    try std.testing.expect(action.hasSecrets());
    action.wipeSecrets();
    try std.testing.expect(std.mem.allEqual(u8, action.request.recover.recovery_key, 0));

    var removal = try init(3, .{ .remove_devices = .{ .device_ids = &.{"PHONE"}, .auth = .{ .password = .{ .user = "@alice:matrix.test", .password = "synthetic", .session = "s" } } } });
    defer removal.deinit();
    try std.testing.expect(removal.hasSecrets());
    removal.wipeSecrets();
    try std.testing.expect(std.mem.allEqual(u8, removal.request.remove_devices.auth.?.password.password, 0));

    var change = try init(4, .{ .change_password = .{ .new_password = "new", .auth = .{ .password = .{ .user = "@alice:matrix.test", .password = "old" } } } });
    defer change.deinit();
    change.wipeSecrets();
    try std.testing.expect(std.mem.allEqual(u8, change.request.change_password.new_password, 0));
    try std.testing.expect(std.mem.allEqual(u8, change.request.change_password.auth.?.password.password, 0));

    var create = try init(2, .{ .create_room = .{ .options = .{ .invite = &.{ "@bob:matrix.test", "@eve:matrix.test" } }, .encrypted = true } });
    defer create.deinit();
    try std.testing.expectEqualStrings("@eve:matrix.test", create.request.create_room.options.invite[1]);
    try std.testing.expect(!create.hasSecrets());
}
