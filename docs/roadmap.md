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

Target Linux, macOS and Windows on x86_64 and aarch64. Verify native binaries first. Progress to Linux tarballs, AppImage, Flatpak and AUR, macOS DMG and Homebrew, Windows portable, installer and WinGet. Review signing, notarization and third-party notices before distribution.
