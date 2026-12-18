# Desktop verification

Run `zig build check` for formatting and compilation and `zig build test` for the headless NanoUI test. Run `zig build ci` in Debug and with `-Doptimize=ReleaseSafe` for both. Dependencies must be available before offline testing. The initial interaction opens and dismisses build information without a display or account.

CI targets Linux, macOS and Windows. A green build on one runner does not verify every architecture, input method, GPU or screen reader. Test keyboard focus, IME, clipboard, scaling, text shaping and assistive technology on real desktops before claiming support.

As features land, add state tests, representative snapshots, SDK integration and end-to-end sessions with disposable users. Exercise switching rooms during sync, media loading above the viewport and incoming messages while reading history. Isolate live credentials from fork builds. Use deterministic clocks, bounded waits and regression cases for every reproduced bug. Never mask failures with retries.

Record hardware, build mode, display, dataset and cache state with benchmarks. Initial goals are a restored window under 500 ms, idle CPU under 1%, light session memory under 150 MB, 60 FPS scrolling, cached room changes under 50 ms and typing feedback within one frame. These are unverified targets.

## Password sign-in and registration

The offline suite checks required fields, remote HTTP rejection, masking and password undo history. Run `zig build synapse` on Linux with Docker Compose and OpenSSL for the live headless test. The pinned SDK fixture starts isolated Synapse and PostgreSQL containers, registers disposable users and passes a random password on stdin. The test checks a rejected password, a successful retry, the displayed Matrix ID and logout. The desktop test enables registration only in a temporary copy of the loopback fixture. It creates a new account, checks the signed-in identity, signs out and tries the same username again. The fixture removes its containers and volumes on exit.

The SDK targets Matrix v1.19. The desktop uses the [Matrix v1.20 legacy login flow](https://spec.matrix.org/v1.20/client-server-api/#login) with an explicit homeserver URL.

[Matrix v1.20 registration](https://spec.matrix.org/v1.20/client-server-api/#post_matrixclientv3register) supports several verification flows. Zatrix handles direct success, dummy verification and an invitation token with an optional final dummy stage. The offline suite checks stage selection, unsupported terms, keyboard navigation and clearing secrets when switching forms.

## Appearance

Headless tests cover the dark default, switching presets, keeping the username across navigation, filtering sample rooms and returning to sign-in at 375 points wide. Capture the catalog on Linux with `zig build run -- --components --nanoui-snapshot=zig-out/components.png`.

## Read-only workspace

Headless tests cover filtering, selection, compact navigation and a failed refresh with cached content. The Synapse probe creates a room after initial sync, sends a random marker using the [Matrix send endpoint](https://spec.matrix.org/latest/client-server-api/#put_matrixclientv3roomsroomidsendeventtypetxnid) and checks the timeline before and after reopening the workspace with the same session. The fixture removes its temporary cache on exit.

Capture the offline workspace with `zig build run -- --preview --nanoui-snapshot=zig-out/rooms.png`. Add `--paper` for a light capture or `--nanoui-script=click:Engineering` to see the encrypted placeholder.
