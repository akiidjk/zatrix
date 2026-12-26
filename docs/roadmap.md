# Desktop milestones

Release numbers are independent targets. Each stage requires the [workflow](workflow.md).

| Stage | Acceptance scenario |
| --- | --- |
| Z0 · 0.1 preview | Build the native window and exercise its controls headlessly. |
| Z1 · Shell | Navigate a resizable workspace with keyboard and mouse. |
| Z2 · Sessions | Sign in and restore isolated accounts through the SDK. |
| Z3 · 0.2 | Filter rooms and switch conversations without blocking input. |
| Z4 · Timeline | Scroll variable-height messages without jumps while media loads. |
| Z5 · 0.3 | Preserve drafts and reconcile queued messages after reconnect. |
| Z6 · 0.4 | Verify devices and restore encrypted conversations. |
| Z7 · Media | Send attachments and browse edits, replies, reactions and threads. |
| Z8 · 0.5+ | Navigate Spaces, search and configure private notifications. |
| Z9 · Desktop | Verify accessibility, localization and native OS behavior on each target. |
| Z10 · 1.0 | Verify installation, upgrades, performance and release evidence. |

## Planned features

Feature work targeted after Z8 for full Element parity.

### Calls & real-time

| Feature | Scope |
| --- | --- |
| Voice calls (1:1) | 1:1 audio calls using SDK VoIP signaling (`m.call.*`, TURN) with media transport, microphone/speaker selection, mute and hold. |
| Video calls (1:1) | 1:1 video calls on top of voice calls with camera capture, video toggle, screen sharing and full-window or PiP layout. |
| Video rooms | Persistent group voice/video rooms (MatrixRTC / Element Call: MSC3401, MSC4143 `m.call.member`) with participant grid and screen sharing. |

### Messaging & timeline

| Feature | Scope |
| --- | --- |
| Poll support | Create, vote in, edit and end disclosed or undisclosed polls (MSC3381 `m.poll.*`) in plain and encrypted rooms. |
| In-timeline find (`Ctrl+F`) | Inline find bar inside the active conversation with match highlighting, next/previous stepping and escalation to full search. |
| Export chat | Export room history as HTML, plain text or JSON with selectable message range, optional attachments and decrypted E2EE messages. |
| Slash commands | Composer commands such as `/me`, `/nick`, `/topic`, `/join`, `/kick`, `/ban`, `/shrug` and `/spoiler`. |
| Stickers & custom emoji | Send and display stickers (`m.sticker`) and custom emoji packs (MSC2545). |
| Location sharing | Share and preview static or live locations (`m.location`, MSC3488). |
| Spoilers & math | Render and compose spoiler spans (`data-mx-spoiler`) and LaTeX math expressions. |
| Composer spellcheck | Native spellchecking and correction suggestions in the message composer. |
| Read receipt avatars | Per-message "seen by" member avatars in the timeline. |
| Mark room as unread | Toggle unread state per room (`m.marked_unread`, MSC2867) synced across clients. |
| Event source & reporting | Inspect raw event JSON ("View Source") and report abusive messages or users to the homeserver. |

### Rooms, Spaces & safety

| Feature | Scope |
| --- | --- |
| Section management | Collapsible, reorderable sidebar sections, Low Priority (`m.lowpriority`), custom room tags (`u.*`) and room-to-section assignment. |
| Favorite contacts & Spaces | Favorite people/direct chats (including from user cards) and pin/order favorite Spaces distinctly in the rail, sidebar and Home. |
| Ignore & block users | Manage `m.ignored_user_list` to hide messages, invites and notifications from ignored users. |
| Room settings & permissions | Edit room avatar, history visibility (`world_readable`, `shared`, `invited`, `joined`), guest access, enable E2EE on existing rooms and fine-grained power levels. |
| Knock approval queue | Review, approve or reject pending knock requests for restricted rooms. |
| Room upgrades & tombstones | Upgrade room versions and follow `m.room.tombstone` links smoothly across upgraded rooms. |
| Space ordering & suggested rooms | Reorder child rooms within a Space and mark rooms as suggested. |
| Manual DM toggle | Mark or unmark any room as a Direct Message (`m.direct`) by hand. |

### Auth, accounts & E2EE

| Feature | Scope |
| --- | --- |
| OAuth 2.0, SSO & QR login | Wire the SDK's OAuth 2.0 and legacy SSO flows into sign-in, plus QR code login. |
| Multi-account support | Switch between and persist multiple isolated Matrix accounts in one window. |
| QR code device verification | Scan and display QR codes alongside existing SAS verification. |
| Account & session management | Rename devices, remotely sign out other sessions, change password, manage 3PIDs and deactivate account. |

### Sync, presence & desktop

| Feature | Scope |
| --- | --- |
| Presence & custom status | Display and update user presence (`m.presence`: online, unavailable, offline) and status messages. |
| Sliding Sync | Support Simplified Sliding Sync (MSC4186) for fast startup and low bandwidth on large accounts. |
| Deep links | Handle `matrix:` URIs and `matrix.to` links from the OS to jump to rooms, users and events. |
| Cross-platform notifications | Add macOS and Windows notification adapters and support clicking a notification to open the target room. |
| Breadcrumbs / recent rooms | Quick recent-room strip for hopping between active conversations. |
| Widgets & integrations | Evaluate native support or external handoff for room widgets and integrations without embedding a browser engine. |

Target Linux, macOS and Windows on x86_64 and aarch64. Verify native binaries first. Progress to Linux tarballs, AppImage, Flatpak and AUR, macOS DMG and Homebrew, Windows portable, installer and WinGet. Review signing, notarization and third-party notices before distribution.
