# Security

This project is pre-release. No version has received a security audit. Use synthetic data for testing.

Report vulnerabilities via [GitHub private reporting](https://github.com/akiidjk/zatrix/security/advisories/new) when enabled. If unavailable, request a private contact from the maintainer without disclosing details publicly. Include affected revision, impact and a minimal sanitized reproduction.

Coordinate disclosure with the maintainer. Prepare a private fix and regression test, review it independently, then publish an advisory and upgrade guidance.

Never record credentials, tokens, keys, message bodies, full payloads or unnecessary identifiers in diagnostics. Test redaction. No analytics, automatic crash uploads or silent plaintext credential fallback. Treat server content, media and local files as untrusted. Bound memory, time and input sizes. Never downgrade an encrypted send to plaintext. Desktop notifications leave the app: the notification server may show them on a locked screen and store them. They carry no room, sender, picture or text unless the user chooses more, and full content also covers decrypted messages. Zatrix wipes its own copies and writes none to a file, but not those that the system makes. What the system reports back is only a number, which leads to a room only if Zatrix gave it to a notification of the account that is signed in.

A new recovery key is shown once and stored nowhere by Zatrix. It leaves the app only if the user copies it, which puts it on the system clipboard, or saves it to a new file that only its owner can read where the platform allows. It is hidden from screen readers, which can copy or save it instead. An exported room key file can decrypt messages; it is protected only by its passphrase.

Saved sessions and crypto store passphrases are protected by the OS for the current user, not against other programs that run as that user. This applies to DPAPI on Windows in particular. See [architecture](ARCHITECTURE.md#read-only-workspace-and-session-restoration).

At startup, the rooms and messages stored on this device show before the server confirms the session. So whoever can use the account of the operating system sees them until the server answers, also after the session was ended from another device. That gives nobody more than a start without a network, which shows them for as long as it lasts. Ending a session from elsewhere does not delete what is on this device. Nothing but the check of the session and a refresh of its token goes to the server before it confirms.

## QR codes

The code of a verification and the text of it let whoever has them confirm that verification, so they are secrets until it is over. Zatrix wipes them then, but a copy in the clipboard stays there.

Linking a device gives it the account and the keys of all encrypted messages. The two digits show that nobody else scanned the code, the homeserver has to say that the new device did not exist before, and it has to say that it does before the keys leave. If it says neither, the login ends. The device that shows the page of the homeserver got its address from the other device, so compare the code on it. The homeserver keeps the rendezvous and sees only ciphertext there.

## Calls

Session descriptions and candidates have the network addresses of both sides. They are never logged, left out of **View source**, exports and notifications, and wiped from the memory of a call when it ends. The events themselves are in the database like all others, as the server sent them: in an encrypted room that is ciphertext.

In an encrypted room a call event is encrypted or not sent. If that fails, or nobody can say whether the room is encrypted, the call ends. Call events that arrive unencrypted in such a room are ignored.

A direct connection shows the other person the address of this device. **Always use a relay** under **Settings → Audio & Video** prevents that, and a call then fails if the homeserver offers no relay. Nothing contacts the other side before the user accepts a call, and the microphone and the camera stay off until then.

Zatrix never reads the position of the device. A location is what the user types. The homeserver sees that somebody shares live and for how long, also in an encrypted room, where the positions are encrypted. **Open in map** gives the coordinates to openstreetmap.org, and nothing contacts it before.

The media helper runs outside of the app and gets TURN credentials, session descriptions and the token for a call server, but no Matrix access token. The app checks all it answers and trusts no size in the shared memory. **The helper has no sandbox yet**, although it decodes what other people send: Opus and VP8 only, with elements of GStreamer that Zatrix names and nobody else can choose. In a call room these are all members of the call.

Call rooms are not end-to-end encrypted. The call server can hear and see everything, and the lobby and the dialog that creates such a room say so. In an encrypted room, or where nobody can say whether it is encrypted, Zatrix does not join. Zatrix only connects to call servers that the homeserver of the user offers, over HTTPS and never on a loopback or private address. The address is checked before the connection, so DNS rebinding between the two remains possible. The call server gets an OpenID token and no Matrix access token. It also learns the network address of this device: **Always use a relay** is only for direct calls. Its tokens stay in memory, are never logged, go to the server in a header and not in the address, and are wiped after the call. Who is connected there without being in the call of the room is neither played nor shown: the helper asks the server only for what the app wants, and drops what comes without that. The user gets a warning, as they may listen.

Leaving a call room tells the room. After a crash a delayed event does that, and on homeservers without those the user is listed for up to 10 minutes.

## Links from other people

For a card below a message, Zatrix asks the homeserver about the linked page with `GET /_matrix/client/v1/media/preview_url`. It never connects to the page, so the page does not learn the IP address of the reader, and a link cannot reach the network of the reader. The picture also comes from the homeserver: an `og:image` that is no `mxc://` address is ignored.

The homeserver does fetch the page, so a message could aim it at something internal. `src/client/LinkPreview.zig` asks only about `http` and `https` addresses with a public host name and the default port. It refuses every IP address in any notation, names without a dot, names of local networks such as `.local` and `.internal`, characters outside ASCII, and addresses with a user name. It cannot know what a public name resolves to. That check belongs to the homeserver, as `url_preview_ip_range_blacklist` in Synapse. The fragment of a link stays on the device, as it can hold a key.

In an encrypted room, asking would tell the homeserver which links are in the messages. Previews are off there unless the user turns them on. The answer is bounded text, control and direction characters are removed, and the card always shows the real host. A click opens the address of the message, never one that the page gave.

Links to Matrix can also come from outside the app. `src/client/DeepLink.zig` takes only `matrix:` URIs and `https://matrix.to/#/` addresses of at most 2,048 bytes, checks every ID and server name with the SDK, and refuses broken percent encoding, control and direction characters and path segments of dots. Following a link sends no request that joins, creates or accepts anything: it opens what is already there, or a dialog with the ID and the servers it would join through. A link that waits for the first sync is one at most, only in memory, and gone after signing out. A joined room is also found by the aliases it claims for itself, which nobody proved.

A second start hands its link to the running app. On Linux and macOS that is a Unix socket in the data folder which only the user can open, and the lock beside it is private too. On Windows it is a message to a hidden window. That one has no access control of its own: programs on the same desktop reach it, unless they have a lower integrity level, and this includes a program that the user started there as somebody else. The app takes at most one link of the length above, treats it as any other from outside, and ignores and never logs the rest. All that such a message can do is bring the window to the front and show what a link shows.

## Sound from other people

The encoder of libopus runs in the app, but only on what the microphone of the user records. The microphone is on only while the composer shows it.

libopus and miniaudio are C and read what others send, so a helper process runs them, not the app. Other helpers read MP4 and WebM files with the decoders of the system: one for the sound, and one for the pictures of a video. On Linux that is GStreamer, and they have a profile of their own. On macOS and Windows a reader in Zig takes the file apart, and AudioToolbox and VideoToolbox, or Media Foundation, get only single packets. The app takes no picture that is larger than it asked for. It gets the clip through a pipe and no arguments, files or environment that say anything about it, and returns only samples, which the app checks. It holds no token, key or message. Zatrix never writes a clip or its samples to a file, but the system can write memory to the disk when it swaps or hibernates. The app and the helper wipe them, but copies in the sound system are out of reach, and a helper that has to be killed leaves its memory to the system. If a step of the sandbox fails, the clip does not play.

A clip is read once the user plays it. The exception is the cover of a video without a thumbnail: while **Load pictures automatically** is on, a video of up to 16 MB that comes into view is loaded and given to the helper for pictures without a click.

| System | What the helper cannot do | Limits | Tested |
| --- | --- | --- | --- |
| Linux, x86_64 and aarch64 | seccomp allows 16 system calls: memory that cannot run, reading stdin, writing stdout. Landlock denies files and TCP too where the kernel has it. | 1 GiB of memory, 2 hours of computing, no core dump, no tracing by other processes of the user | On x86_64, in every test run |
| Linux, MP4 and WebM files, sound and pictures | The same 16 system calls and Landlock. Four more fail instead of ending the helper, because the libraries try them and go on without: `openat`, `sched_getaffinity`, `socketpair`, and `write` to anything but stdout. | The same | On x86_64, in every test run on a system with the decoders. CI requires them. |
| macOS | The profile `(deny default)` denies files, network and other processes. The helper can still make a socket, but not connect, listen or send with it. `sandbox_init` is deprecated but has no replacement for a program without a bundle. | 2 hours of computing, no core dump. The system does not enforce a limit on memory. New executable memory is not denied. | In CI, on arm64 with macOS 26.7.3 only. Denied there: reading and writing a file, connecting over TCP, listening, sending a datagram, starting a process and signalling the app. The limits are not tested. |
| macOS, MP4 files, sound and pictures | The same profile, without an exception. But what the decoders opened before it stays open: a connection to `VTDecoderXPCService` or to the driver of the video hardware. A clip that takes over the helper for pictures can talk to them, so an error there is in its reach. | The same | In CI, on the same system, with the same list and the decoders open |
| Windows | A restricted token at untrusted integrity opens no protected object: its user and groups stay enabled, but access also needs the one restricting SID, which nothing grants. It has no privilege but `SeChangeNotifyPrivilege`. A job object denies other processes and the desktop. Weaker than Linux: the kernel still accepts every system call, and objects without access control stay open, which can include some file systems. | 1 GiB of memory | In CI, on x86_64 with Windows Server 2025. Denied there: files and folders of the user, a file of the system, the registry, connecting, listening and sending a datagram, starting a process, opening the app to look at it, read its memory or end it, and more than 1 GiB. New executable memory and threads are not denied. The clipboard, windows and named pipes are not tested. |
| Windows, MP4 files, sound and pictures | The same token and job. The decoder for pictures starts threads, which have the same token. | The same | In CI, the decoders work in it. The list above is tested without them. |

The helpers for MP4 and WebM files open the libraries and plugins of the system, and on macOS and Windows decode a small clip of our own, before they enter the sandbox and before they read the first byte of the clip. Their start-up code, and that of all they depend on, runs without the sandbox, as in any program that links them. On Linux the clip chooses only among the elements that `src/SystemClip.zig`, `src/SystemSound.zig` and `src/SystemVideo.zig` name, and there is none for files or the network. The updates of these libraries come from the system, not from Zatrix. A helper wipes the clip and what it returns, but not the copies inside the libraries of the system, which go back to the system when it ends.

The helper ends with the app: its pipe closes, on Linux and macOS a busy helper looks for its parent after each second of computing, and on Windows the job object ends it. A clip that takes over the helper on Linux or macOS can prevent the first two. It stays in the sandbox and can only compute, until the limit of two hours.
