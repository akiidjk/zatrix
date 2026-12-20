# Desktop capabilities

| Feature | Desktop status | SDK dependency | Evidence |
| --- | --- | --- | --- |
| Native preview | Experimental | None | Headless details interaction |
| Account registration | Experimental | Username availability, registration and UIA | Disposable Synapse signup and duplicate username. One-use token tested manually on isolated Synapse |
| Password sign-in and logout | Experimental | Matrix v1.19 SDK auth | Headless interaction and disposable Synapse |
| Single-account session restore | Experimental | `Session.init`, `whoami`, `refresh`, `logout`, SQLite cache | Fake secret store offline suite, opt-in isolated Linux Secret Service integration test (`zig build test-secret-store`; memory-only on non-Linux targets), and disposable Synapse restart probe |
| Account and room navigation | Experimental (single account) | Auth, sync, `rooms`, `messages`, SQLite cache | Headless UI suite (Stitch shell, filter pills, compact `<780px`, directory, settings, shortcuts) and loopback M6 room actions (`createRoom`, `join`, `leave`, `invite`, `typing`, `receipt`, `read_markers`, `filter`, gap backfill) |
| Timeline navigation and stability | Experimental (local cache + server gap backfill) | `Store.timeline`, `Store.fillGap`, `SyncStore.Room` unread counts | Headless UI and `Inbox.Reader` tests covering 50-event pagination, server gap backfill, author grouping, UTC date dividers, unread/mention badges, **New messages** boundary, **Jump to latest**, anchor preservation on prepend, live sync, and above-viewport height growth, and sign-out state cleanup |
| Offline conversation & unencrypted messaging | Experimental (text & media) | `SyncClient.sendText`, `Outbox`, SQLite outbox | Headless UI and loopback tests covering drafts, local echo, offline retry with same `transaction_id`, `Retry-After` reporting, terminal failure dismiss, token refresh, encrypted-room refusal without `-Dcrypto=true`, and long-poll cancel |
| Encrypted chat (Z6) | Experimental (`-Dcrypto=true`) | `matrix_crypto` (`Client`, `Outbox`, `replay`, `verification`, `backup`) | Loopback `-Dcrypto=true` suite covering two-store sync commit ordering, keyring-locked deferral, encrypted send/decrypt round-trip, cross-signing + SAS verification, key backup + SSSS recovery, and encrypted room key file export/import (live Synapse and desktop rendering unverified) |
| Media & attachments (Z7 partial) | Experimental | `media`, `encrypted_media`, `media_events`, `MediaCache` | Loopback and headless UI suite covering plain & encrypted v2 uploads/downloads, bounded disk `MediaCache` LRU eviction, ciphertext-only encrypted caching, SHA-256 tamper rejection, timeline media cards, and Media & files browser |
| Rich relations and Spaces | Planned Z7–Z8 | Relations and Spaces | Missing |

Track protocol coverage in the [SDK matrix](https://github.com/akiidjk/matrix-sdk-zig/blob/main/docs/protocol-support.md). Treat Element as a long-term feature reference. Require verified behavior before promotion from experimental to preview or stable. Document replacements for deprecated features.
