# Desktop capabilities

| Feature | Desktop status | SDK dependency | Evidence |
| --- | --- | --- | --- |
| Native preview | Experimental | None | Headless details interaction |
| Account registration | Experimental | Username availability, registration and UIA | Disposable Synapse signup and duplicate username. One-use token tested manually on isolated Synapse |
| Password sign-in and logout | Experimental | Matrix v1.19 SDK auth | Headless interaction and disposable Synapse |
| Account and room navigation | Planned Z2–Z3 | Auth and sync | Missing |
| Offline conversation | Planned Z4–Z5 | Timeline, SQLite and outbox | Missing |
| Encrypted chat | Planned Z6 | E2EE | Missing |
| Rich messaging and communities | Planned Z7–Z8 | Media, relations and Spaces | Missing |

Track protocol coverage in the [SDK matrix](https://github.com/akiidjk/matrix-sdk-zig/blob/main/docs/protocol-support.md). Treat Element as a long-term feature reference. Require verified behavior before promotion from experimental to preview or stable. Document replacements for deprecated features.
