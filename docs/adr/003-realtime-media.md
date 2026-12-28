# 3. Keep real-time media out of the process, behind one contract

Accepted on 2026-12-27 for the contract and the scaffold. The choice of a WebRTC build is open.

## What is needed

- Direct calls of two with sound, video and a shared screen, as `m.call.*` version 1 describes them, with ICE, TURN, DTLS-SRTP and the codecs that Element uses.
- Later, rooms with many people through an SFU (MatrixRTC), with keys for each participant.
- Default builds and `zig build ci` without any native dependency for this, and tests without sockets and devices.

## Decision

1. **One contract, `src/calls/MediaEngine.zig`**, for direct calls and the SFU: commands in, events out, and pictures on request. The commands for the SFU are part of it from the start, and the native engine answers them with `error.Unavailable` until it has them. Each event has the number of its session, which never comes twice, so that what arrives late is dropped.
2. **WebRTC runs in a program of its own**, `zatrix-rtc-peer`. It parses media of other people in C++, so a crash must end a call and not the app. It can get a sandbox without limits for the rest of Zatrix. And the app needs no C++ to build.
   The helper itself is Zig, `src/calls/rtc_helper_main.zig` with `RtcHelperHost.zig`: arguments, shared memory, messages and mailboxes, from the same `Protocol.zig` and `FrameMailbox.zig` as the app. C++ is only a thin adapter between a media library and the C functions of `native/rtc/common/adapter.h`. `peer/` is the one for WebRTC and `livekit/` the one for LiveKit, which makes the program `zatrix-rtc-sfu`. So the layout of a message or a mailbox exists once, and no adapter can get it wrong.
3. **Pipes for messages, shared memory for pictures.** A picture of 1920 x 1080 has 8 MiB, which is too much for a pipe 30 times a second. A mailbox of three slots per track keeps the newest one, so a slow window costs pictures and no memory. The messages are bounded and have a version.
4. **Rules, signaling and media are separate.** `DirectCall` is pure, so races between devices are tests with a clock that we set.
5. **`-Dcalls=off` is the default.** The interface then hides calls, and no invite rings. `-Dcalls=native` installs the helper beside the binary. `zig build` makes it alone, with the scaffold as its adapter, or with the shared library that `native/rtc/CMakeLists.txt` installed in `-Drtc-prefix=...`. The library is shared, as WebRTC brings a C++ runtime of its own.

## What was turned down

- WebRTC linked into the app: a crash or a takeover would have the access token and the keys of the user.
- A web view with a call page: a second browser engine to ship, and its media is outside of our control.
- Our own ICE, DTLS and SRTP: too much code that has to be right.
- Pictures through the pipe: see above.

## Open

- **There is no working media yet.** `zatrix-rtc-peer` speaks the protocol and maps the memory, but its adapter is a scaffold that answers each call with "unavailable".
- Which WebRTC build, its revision and its checksums go into `native/rtc/manifest.json`. Nothing was compared or measured for this so far.
- Shared memory exists for Linux only. macOS and Windows need their own way.
- The sandbox of the helper, which has to allow sockets and devices.
- Echo cancellation, a real ringtone, and the permissions of each system.
