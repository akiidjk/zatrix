# Changelog

## Unreleased

- Play voice messages and sound files (Ogg Opus, MP3, WAV and FLAC) in the conversation, in threads and in the file lists. They load when you press play and go on while you scroll or hide the window. `.m4a` files play too on macOS and Windows, and on Linux if GStreamer and its AAC decoder are installed.
- Play videos up to 50 MiB in the conversation, in threads and in the file lists: MP4 and MOV on macOS and Windows, and also WebM on Linux, as far as the GStreamer of the system decodes them. The arrows beside the time show one over the whole window, and Escape goes back. HDR videos, HEVC on Windows, and all videos on editions of Windows without Media Foundation can still only be saved.
- Paste a picture or a file into the composer to attach it. A pasted picture is never written to disk. A notice says when there is nothing to paste or the picture is over 50 MiB.
- Long conversations scroll smoothly, as only the messages around the view are built. GIFs move only while you see them, and avatars stand still.
- Users have their pictures, and **Settings → Account** (it was Security) changes your own picture and display name. They load only while **Load pictures automatically** is on.
- Click a name or an avatar to see that user: their Matrix ID, role, how many messages they wrote here and since when, and the rooms you share. The moderation actions of a member moved there.
- Code blocks have colours when their fence names the language, as in ` ```zig `. Around twenty languages are known, also HTML and diffs, and other clients are told the language too.
- Click a picture to see it over the whole window. Zoom with the wheel, a pinch, a click or `+` and `-`, drag to move it, and close it with Escape.
- Pin and unpin messages from their menu, and jump to one from the Pinned panel.
- The three dots beside every message are gone. Point at a message, right-click it, or reach its actions with Tab.
- Older messages load by themselves while you scroll up, from this device first and then from the server.
- Set up encryption in the app: cross-signing, key backup with a recovery key, room key export and import, and blocking a device.
- `@` suggests the members of the room. Alt+Up and Alt+Down go through the rooms, with Shift only the unread ones, arrows choose in the quick switcher, and typing goes to the composer without a click.
- Settings last: they are kept in `settings.json` for the next start, also after signing out. A new Chat tab chooses what Enter does, avatars, grouping, Markdown, the actions under the pointer, the size of pictures, a 12-hour clock and the time zone. Times are now local instead of UTC, and pictures load once they are in view.
- Other clients get the Markdown of a message as formatted text, and a Matrix ID or `@room` in a message, reply, edit or thread notifies those users. Matrix IDs with underscores no longer turn italic. The local database is upgraded, and earlier versions refuse it.
- Messages show basic Markdown: bold, italic, strikethrough, code, headings, quotes and lists. Web addresses are highlighted and open in the browser.
- Show WebP pictures everywhere, and AVIF, HEIC, JPEG XL, TIFF and BMP where the system can read them (gdk-pixbuf loaders on Linux, built in on macOS). Of an animation, the first frame shows.
- Pictures keep their proportions, up to 400 × 300, and thumbnails are cropped instead of squeezed. A picture to send has a preview, and its size goes with the message.
- Point at a message for large buttons to react, reply, open a thread, edit or forward it, or right-click it for all actions. Forward a text to another room. Enter picks the first room in the quick switcher.
- What you do shows at once: messages, replies, edits, reactions, deletions, notification modes, read rooms and leaving a room no longer wait for the server. A failed one is undone or offers Retry. Returning to a recent room shows its messages immediately.
- Update NanoUI to 0.16.2. On Linux, files can be dropped on a conversation to attach them.
- Closer to the Stitch design: a full Room moderation & access view, results by sender in the message search, per-room notification modes in the settings, a password Show button, theme switching on the sign-in screen, and attachments in the narrow layout.
- Desktop notifications on Linux that follow the account push rules, generic unless you choose more, with a per-room choice of all messages, mentions only or mute. The unused unread badge setting is gone.
- Moderate a room: remove, ban and unban users, change a member's role, delete other people's messages, and edit the room name, topic and join rule.
- Search messages with Ctrl+F, in this room or all rooms, and jump to a result. Encrypted rooms are searched only on this device. The room filter moved to Ctrl+Shift+F.
- Load the messages from before the first sync of a room, such as after signing in on a new device. Short rooms now show **Load earlier messages** too.
- Show joined Spaces on the rail instead of the room list, browse a Space including rooms you have not joined, explore public rooms, request to join, and create a Space.
- Show rooms you are invited to at the top of the room list, with the inviter's Matrix ID and Accept and Decline.
- Reply, edit and delete own messages, react, and write in threads, in plain and encrypted rooms.
- Add an offline native preview with a build information panel and headless interaction test.
- Include experimental end-to-end encryption in release archives, with its library beside the binary. Linux archives require glibc 2.35 or later.
- Keep **Remember this device** on macOS (Keychain) and Windows (DPAPI). Experimental on macOS and Windows.
