# Desktop milestones

Release numbers are independent targets. Each stage requires the [workflow](workflow.md).

| Stage | Status | Acceptance scenario |
| --- | --- | --- |
| Z0 · 0.1 preview | Done | Build the native window and exercise its controls headlessly. |
| Z1 · Shell | Done | Navigate a resizable workspace with keyboard and mouse. |
| Z2 · Sessions | Done | Sign in and restore isolated accounts through the SDK. |
| Z3 · 0.2 | Done | Filter rooms and switch conversations without blocking input. |
| Z4 · Timeline | Done | Scroll variable-height messages without jumps while media loads. |
| Z5 · 0.3 | Done | Preserve drafts and reconcile queued messages after reconnect. |
| Z6 · 0.4 | Done | Verify devices and restore encrypted conversations. |
| Z7 · Media | Done | Send attachments and browse edits, replies, reactions and threads. |
| Z8 · 0.5+ | Done | Navigate Spaces, search and configure private notifications. |
| Z9 · Desktop | In progress | Verify accessibility, localization and native OS behavior on each target. English and Italian, the accessibility audit, right-to-left layout, shortcut labels and following the system theme are verified headlessly. Open: the [checks on real desktops](testing.md#languages-native-behavior-and-accessibility) on Linux, macOS and Windows. |
| Z10 · 1.0 | Planned | Verify installation, upgrades, performance and release evidence. |

## Feature roadmap (post-Z8)

Feature work targeted after Z8 for full Element parity. See [features.md](features.md) for current verification status and limits.

### Calls & real-time

| Feature | Status | Scope |
| --- | --- | --- |
| Voice calls (1:1) | Experimental | Work on Linux between two Zatrix helpers on one computer, in every room of two. Not tried yet with Element, a real TURN server or real devices at both ends, and missing on macOS and Windows, see [ADR 3](adr/003-realtime-media.md). 1:1 audio calls using SDK VoIP signaling (`m.call.*`, TURN) with media transport, microphone/speaker selection, mute and hold. |
| Video calls (1:1) | Experimental | The same state as voice calls. The screen can be shared on Linux. 1:1 video calls on top of voice calls with camera capture, video toggle, screen sharing and full-window or PiP layout. |
| Video rooms | Experimental | Work on Linux through a LiveKit server on the same computer, for call rooms and for the call of any other room. Not tried yet with a live Synapse, Element Call or real devices, and missing on macOS and Windows. Persistent group voice/video rooms (MatrixRTC / Element Call: MSC3401, MSC4143 `m.call.member`) with participant grid and screen sharing. Still missing: end-to-end encryption of the media, without which encrypted rooms are refused. |

### Messaging & timeline

| Feature | Status | Scope |
| --- | --- | --- |
| In-timeline find (`Ctrl+F`) | Done | Inline find bar inside the active conversation with match highlighting, next/previous stepping and escalation to full search. |
| Export chat | Done | Export room history as HTML, plain text or JSON with selectable message range and decrypted E2EE messages (local cache only, without attachments). |
| Slash commands | Done | Composer commands (`/me`, `/shrug`, `/tableflip`, `/unflip`, `/plain`, `/spoiler`, `/location`, `/nick`, `/topic`, `/join`, `/part`, `/leave`, `/invite`, `/kick`, `/ban`, `/unban`, `/help`) with autocomplete and `//` escaping. |
| Poll support | Done | Create, vote in, edit and end disclosed or undisclosed polls (MSC3381 `m.poll.*`) in plain and encrypted rooms. |
| Read receipt avatars | Done | Per-message "seen by" member avatars in the timeline. |
| Spoilers | Done | Render and reveal spoiler spans (`data-mx-spoiler`) inline alongside `/spoiler` composition. |
| Event source & reporting | Done | Inspect raw event JSON ("View Source") and report abusive messages or users to the homeserver. |
| Mark room as unread | Done | Toggle unread state per room (`m.marked_unread`, MSC2867) synced across clients. |
| LaTeX math | Done | Render `data-mx-maths` with RaTeX and the KaTeX fonts (`-Dmath=true`) or as Unicode text, and compose with `$…$` and `$$…$$` (MSC2191). |
| Stickers & custom emoji | Done | Send and display stickers (`m.sticker`) and custom emojis from the account, rooms and Spaces (MSC2545), also as reactions, make and change packs, and toggle room/Space packs for use across all rooms (`m.image_pack.rooms` / `im.ponies.emote_rooms`). |
| Location sharing | Done | Share and show places and live locations (`m.location`, MSC3488, MSC3489, MSC3672) in plain and encrypted rooms. |
| Composer spellcheck | Done | Misspelled words underlined in the message, edit and thread composers with suggestions, add to dictionary and ignore, leaving out formulas and `:shortcodes:`, using Enchant, NSSpellChecker or the Windows spell checker (not yet tried on a real macOS or Windows desktop). |

### Rooms, Spaces & safety

| Feature | Status | Scope |
| --- | --- | --- |
| Room & Space avatars and dialogs | Done | Room/Space avatars (display, upload/remove, Space creation picker), Space click from Home, and room/Space settings & invites in a shared modal dialog. |
| Section management | Done | Collapsible, reorderable sidebar sections, Low Priority (`m.lowpriority`), custom room tags (`u.*`) and room-to-section assignment. |
| Favorite contacts & Spaces | Done | Favorite people/direct chats (including from user cards) and pin/order favorite Spaces distinctly in the rail, sidebar and Home. |
| Manual DM toggle | Done | Mark or unmark any room as a Direct Message (`m.direct`) by hand. |
| Ignore & block users | Done | Manage `m.ignored_user_list` to hide messages, reactions, replies, search results, invites and notifications from ignored users. |
| Room settings & permissions | Done | History visibility (`world_readable`, `shared`, `invited`, `joined`), guest access, enable E2EE on existing rooms and fine-grained power levels. |
| Named roles | Done | Names, colors and icons for power levels of a room or Space (with Space-wide roles inherited by child rooms and overridable per room), given to members, mentioned with `@`, and shown as colored sender names and icons in timelines and threads. |
| Knock approval queue | Done | Review, approve or reject pending knock requests for restricted rooms. |
| Room upgrades & tombstones | Done | Upgrade room versions and follow `m.room.tombstone` links smoothly across upgraded rooms. |
| Space ordering & suggested rooms | Done | Reorder child rooms within a Space and mark rooms as suggested. |
| Sub-spaces in sidebar & UI | Done | Render nested sub-spaces as collapsible categories in the room list sidebar when viewing a parent Space, and add UI flows to create a sub-space inside a Space and link existing Spaces as children. |

### Auth, accounts & E2EE

| Feature | Status | Scope |
| --- | --- | --- |
| OAuth 2.0 & legacy SSO login | Done | Browser-based OAuth 2.0 (PKCE, dynamic registration, refresh/revoke) and legacy SSO with identity providers (not yet verified against a live server). |
| Device & session management | Done | List, inspect, rename and remotely sign out devices with UIA and OAuth account-management handoff, plus sign-out confirmation. |
| QR login | Done | Sign in with a QR code (MSC4108 of 2024 with the device authorization grant), or link a new device from this one, in both directions and with the keys of the account. Codes are scanned by the other device, or go over as text or a file: no camera and no pictures of codes (not yet verified against a live server or another client). |
| Multi-account support | Done | Switch between and persist multiple isolated Matrix accounts in one window (not yet verified against a live server). |
| QR code device verification | Done | Show a QR code alongside SAS, or enter that of the other side as text or from a file. No camera (not yet verified against another client). |
| Account management | Done | Change the password and deactivate the account with UIA, or hand off to the account page of an OAuth 2.0 server. |
| Email addresses & phone numbers | Done | List, add and remove the 3PIDs of the account with UIA, or hand off to the account page of an OAuth 2.0 server (not yet verified against a live server). |

### Sync, presence & desktop

| Feature | Status | Scope |
| --- | --- | --- |
| Presence & custom status | Done | Display and update user presence (`m.presence`: online, unavailable, offline) and status messages. |
| Sliding Sync | Done | Simplified Sliding Sync (MSC4186, `org.matrix.simplified_msc3575`) with progressive room/Space/invite windowing, active-room subscriptions, bounded `M_UNKNOWN_POS` recovery, device-list invalidation on reset/fallback, live-suffix notification filtering, and automatic fallback to `/v3/sync` (Synapse's MSC4186 endpoint does not push presence deltas; explicit status updates and per-user presence queries remain available). |
| Deep links | Done | Handle `matrix:` URIs and `matrix.to` links from the OS to jump to rooms, users and events. |
| Cross-platform notifications | Done | macOS and Windows notification adapters, and clicking a notification opens the target room (not yet verified on a real macOS or Windows desktop; macOS needs an app bundle). |
| Widgets & integrations | Planned | Evaluate native support or external handoff for room widgets and integrations without embedding a browser engine. |

### Mobile platforms

| Feature | Status | Scope |
| --- | --- | --- |
| iOS support | Planned | Native iOS client built on NanoUI's UIKit/Metal backend with responsive touch navigation, safe-area insets, iOS Keychain session storage, push notifications, media/camera integration, and E2EE (`matrix_crypto`). |
| Android support | Planned | Native Android client built on NanoUI's NativeActivity/OpenGL ES 3 backend with responsive touch navigation, system bar/IME insets, Android Keystore session storage, push notifications, media/camera integration, and E2EE (`matrix_crypto`). |

Target Linux, macOS and Windows on x86_64 and aarch64 first, followed by iOS and Android. Verify native binaries first. Progress to Linux tarballs, AppImage, Flatpak and AUR, macOS DMG and Homebrew, Windows portable and installer, and mobile app bundles (`.ipa` / `.apk`). Review signing, notarization and third-party notices before distribution.
