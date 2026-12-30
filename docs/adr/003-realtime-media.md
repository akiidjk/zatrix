# 3. Keep real-time media out of the process, behind one contract

Accepted on 2026-12-27 for the contract. Since 2026-12-29 direct calls on Linux have media, with the WebRTC of GStreamer, and since 2026-12-30 the calls of rooms too.

## What is needed

- Direct calls of two with sound, video and a shared screen, as `m.call.*` version 1 describes them, with ICE, TURN, DTLS-SRTP and the codecs that Element uses.
- Later, rooms with many people through an SFU (MatrixRTC), with keys for each participant.
- Default builds and `zig build ci` without any native dependency for this, and tests without sockets and devices.

## Decision

1. **One contract, `src/calls/MediaEngine.zig`**, for direct calls and the SFU: commands in, events out, and pictures on request. The commands for the SFU are part of it from the start. Each event has the number of its session, which never comes twice, so that what arrives late is dropped.
2. **WebRTC runs in a program of its own**, `zatrix-rtc-peer`. It parses media of other people in C and C++, so a crash must end a call and not the app. It can get a sandbox without limits for the rest of Zatrix. And the app needs no C++ to build.
   The helper itself is Zig, `src/calls/rtc_helper_main.zig` with `RtcHelperHost.zig`: arguments, shared memory, messages and mailboxes, from the same `Protocol.zig` and `FrameMailbox.zig` as the app. The media is behind a thin adapter with the C functions of `native/rtc/common/adapter.h`. `src/calls/PeerAdapter.zig` is the one for all calls. So the layout of a message or a mailbox exists once, and no adapter can get it wrong.
3. **Pipes for messages, shared memory for pictures.** A picture of 1920 x 1080 has 8 MiB, which is too much for a pipe 30 times a second. A mailbox of three slots per track keeps the newest one, so a slow window costs pictures and no memory. The messages are bounded and have a version.
4. **Rules, signaling and media are separate.** `DirectCall` is pure, so races between devices are tests with a clock that we set.
5. **`-Dcalls=native` is the default on Linux**, and installs the helper beside the binary. Elsewhere the default is `off`, as no helper runs there yet: the interface then hides calls, and no invite rings.
6. **Direct calls use `webrtcbin` of GStreamer, loaded with `dlopen`** when a call or a preview starts, as `src/SystemClip.zig` does for videos. It has ICE, TURN, DTLS-SRTP, Opus and VP8, the system keeps it up to date, and no build needs it. Its interface is C, so this adapter is Zig and no C++ runtime comes in. Without it, a call ends with "unavailable".
7. **Devices are listed without opening them**: microphones and speakers by miniaudio, cameras by asking V4L2 what each `/dev/video*` can do. So the list works without GStreamer too, and no light of a camera goes on. A camera is named after `/dev/v4l/by-id`, so it is found again on another port. **Refresh devices** lists again.
8. **A relay alone is asked for in two places.** `webrtcbin` gets the policy, and `src/calls/Sdp.zig` also takes every other candidate and address out of what leaves the helper.

9. **A shared screen on Linux comes from the desktop portal.** `src/calls/ScreenPortal.zig` asks `org.freedesktop.portal.ScreenCast` over GDBus, loaded with `dlopen`, and `pipewiresrc` of GStreamer reads the pictures. The desktop has the dialog, so Zatrix learns only of what the user picked. The question has a thread of its own, and mute and hangup go on meanwhile. The end of the share closes the session of the portal, and with it the sign of the desktop. If X11 has no such portal, `ximagesrc` takes the whole screen, but never after the user refused, and never under Wayland. Without both, and on macOS and Windows, the user hears that nothing is shared.
10. **The screen is a video of its own**, beside that of the camera, in the stream `zatrix-screen`. The peer agrees to it once in a call, with a new offer. Which video of the peer is its screen follows from `sdp_stream_metadata`, and the helper only guesses. A share that stops leaves its part of the description, so the metadata also says that it is over.
11. **Call rooms speak the protocol of LiveKit themselves**, in `src/calls/SfuCall.zig`, over the same `webrtcbin`. It is a WebSocket with about ten messages that matter here. So one helper serves all calls, capture exists once, and nothing new is shipped. The price is what the SDK of LiveKit does by itself: cameras go out in one size, and a lost connection starts anew instead of going on.

## What was turned down

- The C++ SDK of LiveKit: a large library to ship and keep up to date beside the WebRTC of the system, with no capture of camera or screen for Linux. An adapter for it is in `native/rtc/livekit/`, and nothing uses it.

- WebRTC linked into the app: a crash or a takeover would have the access token and the keys of the user.
- A web view with a call page: a second browser engine to ship, and its media is outside of our control.
- Our own ICE, DTLS and SRTP: too much code that has to be right.
- Pictures through the pipe: see above.

## Open

- Call rooms were tried with LiveKit 1.14.1 and its web client on one computer only, never with Element Call, `lk-jwt-service` or a server on the internet. They have no keys for each participant yet, so encrypted rooms are refused. Several sizes of a camera, which would save the others bandwidth in large calls, and the sound of a shared screen are missing.
- Not tried yet: a call with Element or over a real TURN server, and one with a real camera and microphone at both ends. The tests connect two helpers on one computer with made up sound and pictures.
- `webrtcbin` cannot restart ICE, so a call does not survive a change of the network. Two offers at the same time are left to `DirectCall`, as it can hardly take one back.
- The shared screen was tried by hand with a stand-in for the portal and a private PipeWire 1.6.12. Not tried yet: the portals of GNOME, KDE and wlroots, `ximagesrc`, and a screen shared with or by Element. macOS and Windows have none, and the sound of the screen is not sent.
- PipeWire waits up to 30 seconds for a desktop that agrees to share and then sends nothing. The commands of the call wait with it.
- Hold stops the capture and the playback here, and does not tell the peer. A shared screen is still captured, but not sent, as the desktop would ask again. The rate of the video is fixed at 1.2 Mbit/s, at 0.8 Mbit/s in rooms, and at 2 Mbit/s for the screen.
- The oldest GStreamer that was tried is 1.24.2.
- Shared memory exists for Linux only. macOS and Windows need their own way.
- The sandbox of the helper, which has to allow sockets and devices.
- Echo cancellation, a real ringtone, and the permissions of each system.
