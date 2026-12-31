<div align="center">

<img src="docs/logo.svg" alt="Zatrix logo" width="180">

<h1>Zatrix</h1>

<em>A fast, native Matrix desktop client written in Zig — no Electron, no browser engine.</em>

<p>
  <a href="https://github.com/akiidjk/zatrix/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/akiidjk/zatrix/ci.yml?branch=main&label=CI&style=flat-square&labelColor=141518&color=2F6FED&logo=githubactions&logoColor=white"></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.17" src="https://img.shields.io/badge/Zig-0.17-2F6FED?style=flat-square&labelColor=141518&logo=zig&logoColor=F7A41D"></a>
  <a href="https://spec.matrix.org/v1.19/"><img alt="Matrix v1.19" src="https://img.shields.io/badge/Matrix-v1.19-2F6FED?style=flat-square&labelColor=141518&logo=matrix&logoColor=white"></a>
  <a href="docs/roadmap.md"><img alt="Platforms: Linux, macOS, Windows" src="https://img.shields.io/badge/Desktop-Linux%20%7C%20macOS%20%7C%20Windows-2F6FED?style=flat-square&labelColor=141518"></a>
  <a href="LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/License-AGPL--3.0-2F6FED?style=flat-square&labelColor=141518"></a>
</p>

**[zatrix.org](https://zatrix.org)** · [Quick start](#quick-start) · [Features](docs/features.md) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md) · [Contributing](CONTRIBUTING.md)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/preview-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/preview-light.png">
  <img src="docs/preview-dark.png" alt="Zatrix with a room, its Space, and an open thread" width="840">
</picture>

</div>

---

## Why Zatrix

- **Native, zero Electron.** Built in Zig with [NanoUI](https://github.com/justrach/nanoui) and [matrix-sdk-zig](https://github.com/akiidjk/matrix-sdk-zig). Starts instantly and runs natively on Linux, macOS and Windows.
- **Familiar workspace.** A Spaces rail, filterable room list with unread and `@` mention pills, grouped timelines, and a collapsible side panel for details, members, files, threads and pinned messages.
- **Offline-first & resilient.** Local SQLite caching and a durable outbox preserve drafts per room, queue messages offline, and retry with the same transaction ID on reconnect.
- **End-to-end encryption.** Experimental E2EE via `matrix_crypto`, included in release archives and enabled in source builds with `-Dcrypto=true`, with cross-signing, SAS verification, key backup, and encrypted media that never downgrades to plaintext.

## Quick start

Requires **Zig 0.17.0+** (GTK 3 or 4 on Linux, platform SDK on macOS, Win32 on Windows). Add [rustup](https://rustup.rs) only when building with `-Dcrypto=true` or `-Dmath=true`, which build for the host system only. Without the first, encrypted rooms are read-only. Without the second, LaTeX formulas are Unicode text instead of pictures.

```sh
git clone https://github.com/akiidjk/zatrix.git
cd zatrix

zig build run                   # Launch Zatrix
zig build run -Dcrypto=true     # Launch with E2EE enabled
zig build run -- --version      # Print the version and exit
```

Want to explore the interface without signing in?

```sh
zig build run -- --preview          # Read-only sample workspace (Mono)
zig build run -- --preview --paper  # Read-only sample workspace (Paper)
zig build run -- --components       # Interactive UI & theme catalog
```

## Themes & shortcuts

Zatrix ships with three built-in presets — **Mono** (dark monochrome, default), **Paper** (daylight light) and **Cobalt** (deep slate with cobalt accents) — plus live density, corner radius, accent and contrast controls.

| Shortcut | Action |
| --- | --- |
| `Ctrl+K` | Quick switcher |
| `Ctrl+Shift+P` | Command palette |
| `Ctrl+F` | Find in the open conversation, or search messages elsewhere |
| `Ctrl+Shift+F` | Focus the room filter |
| `Ctrl+Shift+L` / `Ctrl+Shift+B` | Show or hide the room list / the side panel |
| `Ctrl+U` / `Ctrl+Shift+T` / `Ctrl+P` | Members / threads / pinned messages |
| `Ctrl+E` / `Ctrl+O` | Insert an emoji / attach a photo or video |
| `Ctrl+Shift+R` | Mark the room as read |
| `Ctrl+Shift+M` | Microphone on or off in a call |
| `Ctrl+N` / `Ctrl+Shift+N` | New message / notifications |
| `Ctrl+,` | Settings |
| `Ctrl+/` | All shortcuts |
| `Enter` / `Shift+Enter` | Send message / insert newline |

## Status

Zatrix is **experimental** and under active development. Track implemented capabilities in [Features](docs/features.md) and upcoming milestones in the [Roadmap](docs/roadmap.md).

> [!IMPORTANT]
> No independent party has [audited the security](SECURITY.md) of Zatrix — use a disposable test account.
> - Sessions stay **in memory** by default; opt-in **Remember this device** uses the Linux Secret Service (`libsecret`), the macOS Keychain or a DPAPI-protected file on Windows, when available. The macOS and Windows stores are experimental: only automated tests have run them there. macOS releases are unsigned, so macOS may ask for permission again after an update. Encryption keys are kept across restarts only with this option.
> - The local SQLite cache holds **unencrypted** message history on disk and persists after sign-out.

## Development

```sh
zig build test                # Offline headless UI & client tests (no display or keyring)
zig build ci                  # Format check, build and tests
zig build ci -Dcrypto=true    # Full CI suite with E2EE
zig build ci -Dmath=true      # Full CI suite with drawn formulas
zig build test-secret-store   # Live secret store test (Linux needs D-Bus + gnome-keyring)
```

For an offscreen Linux snapshot, run `zig build run -- --preview --nanoui-snapshot=zig-out/preview.png`.

Read [Contributing](CONTRIBUTING.md) first. [Architecture](ARCHITECTURE.md), [design](docs/design.md), [tests](docs/testing.md) and [security](SECURITY.md) go deeper.

## License

[AGPL-3.0](LICENSE)
