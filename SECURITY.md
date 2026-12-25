# Security

This project is pre-release. No version has received a security audit. Use synthetic data for testing.

Report vulnerabilities via [GitHub private reporting](https://github.com/akiidjk/zatrix/security/advisories/new) when enabled. If unavailable, request a private contact from the maintainer without disclosing details publicly. Include affected revision, impact and a minimal sanitized reproduction.

Coordinate disclosure with the maintainer. Prepare a private fix and regression test, review it independently, then publish an advisory and upgrade guidance.

Never record credentials, tokens, keys, message bodies, full payloads or unnecessary identifiers in diagnostics. Test redaction. No analytics, automatic crash uploads or silent plaintext credential fallback. Treat server content, media and local files as untrusted. Bound memory, time and input sizes. Never downgrade an encrypted send to plaintext. Desktop notifications leave the app: the notification server may show them on a locked screen and store them. They carry no room, sender or text unless the user chooses more, and full content also covers decrypted messages.

A new recovery key is shown once and stored nowhere by Zatrix. It leaves the app only if the user copies it, which puts it on the system clipboard, or saves it to a new file that only its owner can read where the platform allows. It is hidden from screen readers, which can copy or save it instead. An exported room key file can decrypt messages; it is protected only by its passphrase.

Saved sessions and crypto store passphrases are protected by the OS for the current user, not against other programs that run as that user. This applies to DPAPI on Windows in particular. See [architecture](ARCHITECTURE.md#read-only-workspace-and-session-restoration).

## Links from other people

For a card below a message, Zatrix asks the homeserver about the linked page with `GET /_matrix/client/v1/media/preview_url`. It never connects to the page, so the page does not learn the IP address of the reader, and a link cannot reach the network of the reader. The picture also comes from the homeserver: an `og:image` that is no `mxc://` address is ignored.

The homeserver does fetch the page, so a message could aim it at something internal. `src/client/LinkPreview.zig` asks only about `http` and `https` addresses with a public host name and the default port. It refuses every IP address in any notation, names without a dot, names of local networks such as `.local` and `.internal`, characters outside ASCII, and addresses with a user name. It cannot know what a public name resolves to. That check belongs to the homeserver, as `url_preview_ip_range_blacklist` in Synapse. The fragment of a link stays on the device, as it can hold a key.

In an encrypted room, asking would tell the homeserver which links are in the messages. Previews are off there unless the user turns them on. The answer is bounded text, control and direction characters are removed, and the card always shows the real host. A click opens the address of the message, never one that the page gave.

## Sound from other people

libopus and miniaudio are C and read what others send, so a helper process runs them, not the app. On Linux other helpers, with their own profile, read MP4 and WebM files with the GStreamer of the system: one for the sound, and one for the pictures of a video. The app takes no picture that is larger than it asked for. It gets the clip through a pipe and no arguments, files or environment that say anything about it, and returns only samples, which the app checks. It holds no token, key or message. Zatrix never writes a clip or its samples to a file, but the system can write memory to the disk when it swaps or hibernates. The app and the helper wipe them, but copies in the sound system are out of reach, and a helper that has to be killed leaves its memory to the system. If a step of the sandbox fails, the clip does not play.

| System | What the helper cannot do | Limits | Tested |
| --- | --- | --- | --- |
| Linux, x86_64 and aarch64 | seccomp allows 16 system calls: memory that cannot run, reading stdin, writing stdout. Landlock denies files and TCP too where the kernel has it. | 1 GiB of memory, 2 hours of computing, no core dump, no tracing by other processes of the user | On x86_64, in every test run |
| Linux, MP4 and WebM files, sound and pictures | The same 16 system calls and Landlock. Four more fail instead of ending the helper, because the libraries try them and go on without: `openat`, `sched_getaffinity`, `socketpair`, and `write` to anything but stdout. | The same | On x86_64, in every test run on a system with the decoders. CI requires them. |
| macOS | The profile `(deny default)` denies files, network and other processes. The helper can still make a socket, but not connect, listen or send with it. `sandbox_init` is deprecated but has no replacement for a program without a bundle. | 2 hours of computing, no core dump. The system does not enforce a limit on memory. New executable memory is not denied. | In CI, on arm64 with macOS 26.7.3 only. Denied there: reading and writing a file, connecting over TCP, listening, sending a datagram, starting a process and signalling the app. The limits are not tested. |
| Windows | A restricted token at untrusted integrity opens no protected object: its user and groups stay enabled, but access also needs the one restricting SID, which nothing grants. It has no privilege but `SeChangeNotifyPrivilege`. A job object denies other processes and the desktop. Weaker than Linux: the kernel still accepts every system call, and objects without access control stay open, which can include some file systems and the network. | 1 GiB of memory | Only that the helper starts with it and decodes, in CI on x86_64 with Windows Server 2025. No test tries what it denies, or the limit. |

The helpers for MP4 and WebM files open the libraries and plugins of the system before they enter the sandbox and before they read the first byte of the clip. Their start-up code, and that of all they depend on, runs without the sandbox, as in any program that links them. The clip chooses only among the elements that `src/SystemClip.zig`, `src/SystemSound.zig` and `src/SystemVideo.zig` name, and there is none for files or the network. The updates of these libraries come from the system, not from Zatrix. A helper wipes the clip and what it returns, but not the copies inside GStreamer and its decoder, which go back to the system when it ends.

The helper ends with the app: its pipe closes, on Linux and macOS a busy helper looks for its parent after each second of computing, and on Windows the job object ends it. A clip that takes over the helper on Linux or macOS can prevent the first two. It stays in the sandbox and can only compute, until the limit of two hours.
