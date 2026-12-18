# Desktop architecture

The UI thread owns form state and one optional in-memory Matrix session. A cancellable background job runs SDK requests while the form is hidden. Shutdown joins that job before releasing the session and input buffers. See [principles](docs/philosophy.md) and [the toolkit decision](docs/adr/001-native.md).

For multiple accounts, keep one application state owner on the UI thread. Views emit actions. The owner sends commands to one SDK client per account and consumes bounded incremental updates. Recover from missed updates with a snapshot. Preserve draft, focus and timeline position per account and room. Cancel outstanding work before releasing session or window state.

Network, persistence and media decoding must stay off the UI thread. The SDK owns room state, timeline relations, crypto and outbox recovery. Never query its database from views. Keep matrix_sdk pinned by revision and hash. Import matrix through Zig's package manager and keep local overrides untracked.

Platform adapters provide notifications, shortcuts, clipboard, dialogs, file handling, deep links, tray behavior and secrets. Use Secret Service on Linux, Keychain on macOS and Credential Manager or DPAPI on Windows. Do not persist secrets when a protected store is unavailable. Desktop releases require E2EE.
