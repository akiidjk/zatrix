# Desktop capabilities

| Feature | Desktop status | SDK dependency | Evidence |
| --- | --- | --- | --- |
| Native preview | Experimental | None | Headless details interaction |
| Account registration | Experimental | Username availability, registration and UIA | Disposable Synapse signup and duplicate username. One-use token tested manually on isolated Synapse |
| Password sign-in and logout | Experimental | Matrix v1.19 SDK auth | Headless interaction and disposable Synapse |
| Single-account session restore | Experimental | `Session.init`, `whoami`, `refresh`, `logout`, SQLite cache | Fake secret store offline suite, opt-in isolated Linux Secret Service integration test (`zig build test-secret-store`; memory-only on non-Linux targets), and disposable Synapse restart probe |
| Account and room navigation | Experimental (single account) | Auth, sync and SQLite cache | Headless UI suite and disposable Synapse |
| Timeline navigation and stability | Experimental (local cache) | `Store.timeline`, `SyncStore.Room` unread counts | Headless UI and `Inbox.Reader` tests covering 50-event pagination, author grouping, UTC date dividers, unread/mention badges, **New messages** boundary, **Jump to latest**, anchor preservation on prepend, live sync, and above-viewport height growth, and sign-out state cleanup |
| Offline conversation & unencrypted messaging | Experimental (text only) | `SyncClient.sendText`, `Outbox`, SQLite outbox | Headless UI and loopback tests covering drafts, local echo, offline retry with same `transaction_id`, terminal failure dismiss, token refresh, encrypted-room refusal, and long-poll cancel |
| Encrypted chat | Planned Z6 | E2EE | Missing |
| Rich messaging and communities | Planned Z7–Z8 | Media, relations and Spaces | Missing |

Track protocol coverage in the [SDK matrix](https://github.com/akiidjk/matrix-sdk-zig/blob/main/docs/protocol-support.md). Treat Element as a long-term feature reference. Require verified behavior before promotion from experimental to preview or stable. Document replacements for deprecated features.
