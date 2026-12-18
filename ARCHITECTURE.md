# Desktop architecture

The UI thread owns form state and one optional in-memory Matrix session. A cancellable background job runs SDK requests while the form is hidden. Shutdown joins that job before releasing the session and input buffers. See [principles](docs/philosophy.md) and [the toolkit decision](docs/adr/001-native.md).

For multiple accounts, keep one application state owner on the UI thread. Views emit actions. The owner sends commands to one SDK client per account and consumes bounded incremental updates. Recover from missed updates with a snapshot. Preserve draft, focus and timeline position per account and room. Cancel outstanding work before releasing session or window state.

Network, persistence and media decoding must stay off the UI thread. The SDK owns room state, timeline relations, crypto and outbox recovery. Never query its database from views. Keep matrix_sdk pinned by revision and hash. Import matrix through Zig's package manager and keep local overrides untracked.

Platform adapters provide notifications, shortcuts, clipboard, dialogs, file handling, deep links, tray behavior and secrets. Use Secret Service on Linux, Keychain on macOS and Credential Manager or DPAPI on Windows. Do not persist secrets when a protected store is unavailable. Desktop releases require E2EE.

## Read-only workspace and session restoration

Opt-in session persistence ("Remember this device") stores one single-account session record in OS-protected credential storage off the UI thread. On Linux, `SecretStore` loads `libsecret-1.so.0` at runtime and uses Secret Service (`org.zatrix.Session`, default collection) when a session D-Bus is present; when unavailable (or on targets without a native adapter yet), Zatrix stays memory-only and states so in the UI without writing credentials to SQLite, files, argv or logs.

On startup, a cancellable background job loads any saved record, reconstructs the session through `Session.init`, and verifies the same user and device with `whoami` (refreshing once if the access token expired). Permanent auth failures or identity mismatches clear saved credentials and return to sign-in. Transient offline failures preserve saved credentials and open the workspace in offline cache-only mode, loading cached rooms and timelines from SQLite without sending network requests until the user retries.

The sync job loads the device checkpoint, verifies an offline-restored session before live sync, serializes token refresh with `SyncClient.next`, persists rotated tokens before resuming sync, and saves each successful batch before publishing a sorted snapshot of joined rooms. On failure it drops the in-memory sync store so retry starts from disk. A second job reads the selected timeline through an independent SDK SQLite connection using only immutable session identity. Each job owns its snapshot until the UI joins it. Changing rooms joins the reader before freeing the room ID. Signing out or closing joins both jobs before releasing the session; logout clears saved credentials (with an offline local sign-out fallback when the server is unreachable). The unencrypted room cache remains on disk after logout.
