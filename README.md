# Zatrix

A native Matrix desktop client written in Zig with [NanoUI](https://github.com/justrach/nanoui/tree/v0.15.0). Licensed under [AGPL-3.0](LICENSE).

**Experimental Matrix sign-in.** Enter the trusted homeserver base URL, username or Matrix ID and password for a disposable test account. Zatrix checks for password support through [matrix-sdk-zig](https://github.com/akiidjk/matrix-sdk-zig) before submitting credentials. Use HTTPS except for local loopback tests.

Select **Create account** to register on a trusted homeserver. Enter a local username such as `alice` and a password. Add a registration token if the server requires one. Zatrix checks username availability when supported and signs in after registration. For email, CAPTCHA, terms or other verification steps, complete signup on the server's website.

Sign out before closing to revoke the session on the server and remove any remembered credentials. By default, sessions stay in memory only and are discarded when you close the window. When an OS secret store is available, check **Remember this device** to persist a single account across restarts: Linux Secret Service via `libsecret-1.so.0`, the macOS Keychain, or on Windows a DPAPI-protected file (`%LOCALAPPDATA%\zatrix\session.dpapi`). The macOS and Windows stores are experimental: only automated tests have run them on those systems. macOS releases are unsigned, so after an update macOS may ask for permission to use the saved item. Linux without a session D-Bus stays memory-only. On startup, Zatrix verifies a remembered session with the homeserver (refreshing expired tokens automatically) and opens cached rooms if the server is temporarily unreachable. After sign-in, filter joined rooms (unread counts show a pill; mentions add an `@` cue) and select one to browse cached history in 50-event pages (**Load older messages** expands the local window without losing your reading position) and send text messages (Enter sends, Shift+Enter inserts a line break). Adjacent synced messages from the same author within 5 minutes are grouped under UTC date dividers; when scrolled up, new arrivals show a **New messages** divider and a **Jump to latest** action without moving your viewport. Drafts are preserved per room while signed in and cleared only after SQLite commits the queued message. Outgoing messages are queued durably in the SQLite outbox off the UI thread, shown inline with text delivery status (`Sending…`, `Queued offline`, `Sent`, `Failed to send` with **Dismiss**), retried with the same transaction ID when you select **Retry**, and reconciled automatically when echoed by sync. **Load older messages** also fetches older history from the server. Attachments can be sent, previewed and saved (drag-and-drop is not yet available on Linux). Edits, redactions, reactions, replies and threads are shown but cannot be sent yet. Multi-account, spaces, search and notifications are unavailable. See [Features](docs/features.md).

**Encryption** is experimental and unaudited. Release archives include it. Source builds need `-Dcrypto=true`; without it encrypted rooms are read-only. Encryption keys are kept across restarts only with **Remember this device**.

**Local data** — SQLite stores unencrypted events and room state separately for each homeserver, user and device, and never stores passwords or access tokens. Closing the window or signing out leaves these cache files on disk. A fresh login may use a different device and start a new cache. The application uses the `zatrix` folder under `LOCALAPPDATA`, `XDG_DATA_HOME` or `~/.local/share`. Use a disposable account on a trusted device.

## Appearance

Run `zig build run -- --preview` for a synthetic read-only workspace without signing in. Add `--paper` for the light theme.

Zatrix starts in Mono, a dark monochrome theme. Open **UI components** to try Paper or Cobalt and explore the controls. Run `zig build run -- --components` to open the catalog directly. The selection lasts until you quit.

## Build and run

Use Zig 0.17.1 or the supported minimum 0.17.0. The first build fetches pinned dependencies. Linux needs GTK 3 or 4 and a working graphics context for the window. macOS needs the platform SDK. Windows targets Win32.

```sh
zig build
zig build run
zig build test
zig build ci
zig build ci -Doptimize=ReleaseSafe
```

Add `-Dcrypto=true` to these commands for end-to-end encryption. It needs Rust via `rustup` and only builds for the host system.

The default test suite runs without a display or system keyring. On Linux with `dbus-run-session`, `gnome-keyring-daemon`, and `libsecret-1.so.0`, run `zig build test-secret-store` to exercise the live Secret Service adapter in an isolated temporary keyring. On macOS and Windows the same step tests the native store with a separate test item. For an offscreen render on Linux run `zig build run -- --nanoui-snapshot=zig-out/preview.png` after building.

[Architecture](ARCHITECTURE.md) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md) · [Features](docs/features.md) · [Tests](docs/testing.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)
