# Desktop verification

Run `zig build check` for formatting and compilation and `zig build test` for the headless NanoUI test. Run `zig build ci` in Debug and with `-Doptimize=ReleaseSafe` for both. Dependencies must be available before offline testing. The initial interaction opens and dismisses build information without a display or account.

While you work, `zig build test-fast -- rooms_test` runs the tests whose full names contain an argument, or all without any. It does not build the program, and another filter compiles nothing, as `src/test_runner.zig` filters when it runs. Tests that start the program as the helper are skipped, and a filter that matches nothing fails. To run those, use `zig build test -Dtest-filter=Sound.test`, which compiles for every filter. `test-fast` is not part of `ci` and does not replace it.

CI targets Linux, macOS and Windows, each with and without `-Dcrypto=true`. A green build on one runner does not verify every architecture, input method, GPU or screen reader. Test keyboard focus, IME, clipboard, scaling, text shaping and assistive technology on real desktops before claiming support.

As features land, add state tests, representative snapshots, SDK integration and end-to-end sessions with disposable users. Exercise switching rooms during sync, media loading above the viewport and incoming messages while reading history. Isolate live credentials from fork builds. Use deterministic clocks, bounded waits and regression cases for every reproduced bug. Never mask failures with retries.

Record hardware, build mode, display, dataset and cache state with benchmarks. Initial goals are a restored window under 500 ms, idle CPU under 1%, light session memory under 150 MB, 60 FPS scrolling, cached room changes under 50 ms and typing feedback within one frame. These are unverified targets.

## Password sign-in and registration

The offline suite checks required fields, remote HTTP rejection, masking and password undo history. Run `zig build synapse` on Linux with Docker Compose and OpenSSL for the live headless test. The pinned SDK fixture starts isolated Synapse and PostgreSQL containers, registers disposable users and passes a random password on stdin. The test checks a rejected password, a successful retry, the displayed Matrix ID and logout. The desktop test enables registration only in a temporary copy of the loopback fixture. It creates a new account, checks the signed-in identity, signs out and tries the same username again. The fixture removes its containers and volumes on exit.

The SDK targets Matrix v1.19. The desktop uses the [Matrix v1.20 legacy login flow](https://spec.matrix.org/v1.20/client-server-api/#login) with an explicit homeserver URL.

[Matrix v1.20 registration](https://spec.matrix.org/v1.20/client-server-api/#post_matrixclientv3register) supports several verification flows. Zatrix handles direct success, dummy verification and an invitation token with an optional final dummy stage. The offline suite checks stage selection, unsupported terms, keyboard navigation and clearing secrets when switching forms.

## Sound

No test opens a microphone: `Recorder.input` selects a generated tone or the null device. `.pulse` records from a server of your own, as below, with an `audiotestsrc` as the source.

No test opens a sound device: `Sound.output` selects the null device of miniaudio, which only keeps the time. One test on Linux points libpulse at a socket that never answers, and is skipped without that library. To try a real server, start PipeWire with a null sink in a container without `/dev/snd` and with its own `XDG_RUNTIME_DIR`, never the one of your session. The tests start the real program as the helper, and shell scripts as bad ones that crash, hang or talk nonsense. On Windows the scripts are left out.

`zig build test -Dtest-filter=damaged -Dfuzz-rounds=100000` tries more damaged Opus files than the usual 300. The checksums of their pages are repaired first, or the reader would drop every damaged page.

The clips in `src/testdata` are generated tones of 500 Hz. With ffmpeg and `-map_metadata -1 -fflags +bitexact -flags:a +bitexact`:

| File | Input (`-f lavfi -i`) | Options |
| --- | --- | --- |
| `mono.ogg` | `sine=f=500:r=48000:d=1` | `-c:a libopus -b:a 12k -application voip -frame_duration 20 -page_duration 100000` |
| `stereo.ogg` | `aevalsrc=0.2*sin(2*PI*500*t)\|0.05*sin(2*PI*500*t):s=48000:d=0.5` | `-c:a libopus -b:a 24k -frame_duration 120` |
| `tone.mp3` | `sine=f=500:r=24000:d=1` | `-c:a libmp3lame -b:a 16k -id3v2_version 0` |
| `tone.flac` | `sine=f=500:r=8000:d=0.25` | `-c:a flac -sample_fmt s16` |

`tone.m4a` and `fragments.m4a` are MP4 files with AAC. Both have a creation time, as recordings of a phone do, because the demuxer looks up the time zone for it. Add `-map_metadata -1 -metadata creation_time=2026-01-01T00:00:00Z -fflags +bitexact -flags:a +bitexact`:

| File | Input (`-f lavfi -i`) | Options |
| --- | --- | --- |
| `tone.m4a` | `sine=f=500:r=44100:d=1` | `-c:a aac -b:a 24k -metadata title=Tone` |
| `fragments.m4a` | `sine=f=500:r=48000:d=4` | `-c:a aac -b:a 48k -movflags +frag_keyframe+empty_moov+default_base_moof -frag_duration 500000` |

`left.m4a` has sound only in the first of six channels, without a creation time: `aevalsrc='0.4*sin(2*PI*500*t)|0|0|0|0|0':c=5.1:s=48000:d=1` with `-c:a aac -b:a 192k`.

The videos show the number of each picture as eight bits, black or white, in the upper half, and red and blue in the lower half. So a test sees which picture it got, whether it is turned and whether its colours are right. All have 25 pictures a second, and 128x96 pixels unless the table says otherwise: the hardware of a Mac takes nothing as small as 64x48. The filter is `color=c=black:s=SIZE:r=25:d=SECONDS,format=yuv420p,geq=lum='if(lt(Y,H/2),if(mod(floor(N/pow(2,floor(X*8/W))),2),235,16),if(lt(X,W/2),Y1,Y2))':cb='if(lt(Y,H/2),128,if(lt(X,W/2),U1,U2))':cr='if(lt(Y,H/2),128,if(lt(X,W/2),V1,V2))'`, with 81 41, 90 240 and 240 110 for the last six values, which are BT.601. Add `-map_metadata -1 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact`:

| File | Differs in | Options |
| --- | --- | --- |
| `count.mp4` | 3 s, with `sine=f=500:r=48000:d=2` | `-c:v libx264 -preset slow -bf 3 -g 30 -crf 12 -color_range tv -colorspace smpte170m -c:a aac -b:a 24k` |
| `odd.webm` | 63x47, 1 s, with the same sound | `-c:v libvpx-vp9 -g 10 -crf 10 -b:v 0 -color_range tv -colorspace smpte170m -c:a libopus -b:a 16k` |
| `fragments.mp4` | 3 s, then `select='not(eq(mod(n,5),2))'` | `-fps_mode vfr -c:v libx264 -bf 2 -g 15 -crf 12 -color_range tv -colorspace smpte170m -movflags +frag_keyframe+empty_moov+default_base_moof` |
| `wide709.mp4` | 0.2 s, colours 63 32, 102 240, 240 118, then `setsar=2/1,setparams=range=tv:colorspace=bt709` | `-c:v libx264 -crf 8 -color_range tv -colorspace bt709` |
| `full601.mp4` | 0.2 s, colours 76 29, 85 255, 255 107, then `setparams=range=pc` | `-c:v libx264 -crf 4 -color_range pc -colorspace smpte170m` |
| `ten.mp4` | 64x48, 0.2 s, 10 bits | `-vf format=yuv420p10le -c:v libx264 -crf 12` |
| `pq.mp4` | 64x48, 0.2 s, then `setparams=color_trc=smpte2084:color_primaries=bt2020:colorspace=bt2020nc:range=tv` | `-c:v libx264 -crf 12` |
| `hevc.mp4` | 0.4 s | `-c:v libx265 -x265-params log-level=error:info=0 -tag:v hvc1 -crf 12 -color_range tv -colorspace smpte170m` |
| `av1.webm` | 64x48, 0.4 s | `-c:v libsvtav1 -crf 12 -color_range tv -colorspace smpte170m` |
| `resized.webm` | 0.4 s of 64x48, then 0.4 s of 32x64, joined with `-f concat -c copy` | `-c:v libvpx -crf 4 -b:v 1M` |

The clips in `src/warm` are part of the program, which decodes them on macOS and Windows before the sandbox closes. They are one black picture of 640x360 (`color=black:s=640x360:r=25`, `-frames:v 1`, with `libx264 -x264-params aud=0:sei=0` and `libx265 -tag:v hvc1 -x265-params log-level=none:info=0`) and 0.2 s of `sine=440:r=48000` with `-c:a aac -b:a 64k`.

Tests that decode them need, on Linux, the packages in [release](release.md#optional-packages-on-linux) and are skipped without. `-Drequire-decoders=true` makes them fail instead. CI sets it on macOS and Windows, and on Linux after a first run without the packages. WebM files are only decoded on Linux and HEVC not on Windows, so these cases are left out there.

Windows has no `fork`, so `src/sandbox_probe.zig` is a small program for one test of `src/sandbox.zig`. The test does each forbidden thing itself, where it has to work, and then has the probe try it inside the sandbox. It listens on 127.0.0.1 only. The tests for a missing library and a missing decoder always run: they start the helper with a library folder of their own.

## Calls

No test opens a microphone, a camera or a window, and those that open sockets for media stay on this computer. `src/calls/FakeEngine.zig` takes the place of WebRTC: its clock only moves by hand, it is as strict about the order of descriptions and candidates, and two of them can be peers.

- `zig build test-fast -- calls_test.` runs the rules of a call with two and more devices, and the signaling against the loopback homeserver. Run it with `-Dcrypto=true` too, for encrypted rooms.
- `zig build test-fast -- calls_transport_test.` runs the frame mailbox, the messages to the helper, the host inside the helper with an adapter of the test, and a helper that crashes, lies or hangs. It also starts the real `zatrix-rtc-peer`, which lists the devices of this computer, and then has two of them call each other and share their screens. Sound and pictures come from the device `zatrix-test`, which only the tests know, so no test asks the desktop for a screen. Without the [packages for calls](release.md#optional-packages-on-linux) that call is skipped. What starts a helper is for Linux only. No test compiles the LiveKit adapter, see `native/rtc/CMakeLists.txt`.
- `zig build test-fast -- calls_sfu_test.` runs the media of call rooms with real helpers: one that meets a small server of the test, whose media comes from two other helpers, and servers that refuse, lie, go away or say nothing. It needs the same packages. One more test has three helpers in a room of a real LiveKit server and is skipped without one:

  ```sh
  docker run --rm --network host livekit/livekit-server --dev --bind 127.0.0.1 --node-ip 127.0.0.1
  ZATRIX_TEST_LIVEKIT=ws://127.0.0.1:7880 zig build test-fast -- "real LiveKit"
  ```

- `zig build test-fast -- calls_ui_test.` runs the interface headlessly.
- `zig build test-rtc` runs the call rooms alone: the states of a call, who is in it, the requests to the homeserver and the call server, and the interface. They are part of `zig build ci` too.

A green run says nothing about real media. Before calls lose the label Experimental, check on real computers of each system: sound in both directions, echo, camera and screen, the permissions of the system, a call through TURN only, a change of the network, and calls with Element on the web and on a phone. For call rooms, check with a real Synapse, `lk-jwt-service` and LiveKit, with Element Call in the same room, and with a Zatrix that is killed during the call.

## Appearance

Headless tests cover the dark default, switching presets, keeping the username across navigation, filtering sample rooms and returning to sign-in at 375 points wide. Capture the catalog on Linux with `zig build run -- --components --nanoui-snapshot=zig-out/components.png`.

## Spelling

Tests and previews never open the dictionary of the system for the app: `Spellcheck.opener` is null there, or a `spellcheck.Fake`. One test opens Enchant with a dictionary in a temporary `ENCHANT_CONFIG_DIR`, so it neither reads nor changes the words of the user, and is skipped without the library or its provider for Hunspell. Another asks the dictionary of macOS or Windows, where there is one, and adds no word. Check by hand on each system: the marks, a suggestion, and that an added word is known to other programs.

## Formulas

`src/math_test.zig` checks when formulas are drawn, kept and forgotten, with a drawer of its own, so it needs no Rust. `zig build ci -Dmath=true` builds `native/ratex` with Cargo and also draws with the real library. It needs `rustup` and a native build for Linux with glibc, macOS or Windows. The default build leaves it out to stay fast. Tests of the app show formulas as text unless they set `Workspace.math.draw`. Run `cargo test --locked` in `native/ratex` for the limits, bad arguments and hostile sources. Look at real formulas on each system, on a dense and on an ordinary screen.

## Languages, native behavior and accessibility

`src/z9_desktop_test.zig` opens every main screen, settings page, menu and dialog in both languages and several widths. It fails on a control without a name or a stop for Tab, a text left in English, and one that is cut off. Add a new screen to `Screen` there. A new text needs a line in `src/italian.zig`, or the build fails.

It cannot tell how a desktop behaves. Check by hand on each system, and record what was tried:

- Orca, VoiceOver and Narrator or NVDA read the room list, a message and its menu, and a dialog.
- With **Follow the system**, the theme changes when the one of the system does.
- The language is right on the first start, and on macOS the reduced motion of the system is taken over.
- On macOS, **Settings…**, the **Edit** menu and **Quit** work, also while a dialog is open.
- Right to left, with Arabic or Hebrew messages.

## Read-only workspace and session restoration

Headless tests cover filtering, selection, compact navigation, failed timeline refresh with cached content, opt-in "Remember this device", keyring-unavailable memory-only UI, locked-keyring retry, `Session.init` + `whoami` identity checks, cached rooms on the screen while the server holds back its answer to `whoami` and gets no other request, a session that ended or a connection that drops during that check, transient offline cache restore without sending network requests, preserving offline/unverified state across failed logout and task-start failures, serialized sync and token refresh with rotated-token persistence, invalid-session credential clearing without clearing on `OutOfMemory`, offline local sign-out with retry when keyring clearing fails, and raw SQLite inspection confirming passwords and tokens never reach disk. All default tests use an in-memory fake secret store and never interact with personal keyrings.

`src/multi_account_test.zig` runs the window with several accounts against the loopback homeserver (`zig build test-fast -- multi_account`). Two real accounts on a real keyring were not tried yet.

The same suite covers the Windows file store with a stand-in cipher and the mapping of Keychain status codes, on every system.

To verify the live Linux Secret Service adapter (`SecretStore.platform` via `libsecret-1.so.0`) without touching personal keyrings, run the opt-in integration test on Linux with `dbus-run-session` and `gnome-keyring-daemon` installed:

```sh
zig build test-secret-store
```

`zig build test-notify` runs `src/notify_probe.zig` against `src/notify_server.py` (needs `python3` with PyGObject) on a private session bus that activates no service, so no notification reaches the desktop. The probe also receives clicks, dismissals, malformed signals and the end of the server. The adapters of macOS and Windows have no such test: their platform-free parts run everywhere, and showing and clicking a notification has to be checked by hand, on macOS from an app bundle.

The tray tests in `src/ui/Tray.zig` replace the app and its icon with fakes, so no test reaches D-Bus or a system tray. Check the real icon, its menu and hiding the window by hand on each desktop.

`zig build synapse -Dcrypto=true` adds the encrypted scenario in `src/synapse_crypto.zig` to the live Synapse test. Two disposable users drive the desktop state, its worker and `Action` requests with fake secret stores: an encrypted room with invite and join, messages in both directions rendered in each window and stored as `m.room.encrypted` on the server, cross-signing (password authentication when replacing the identity), key backup, recovery on a second device, SAS verification and a restart of both devices of one user. It logs no secrets or message text.

One limit of the pinned SDK shapes the scenario: the crypto backend keeps the sender trust it computed when a room key arrived. Messages whose key arrived before the sender was verified stay **Unverified**. Only keys received afterwards show as verified.

`src/secret_store_test.sh` runs `src/secret_store_probe.zig` inside a clean environment (`env -i`) with temporary `HOME`, `XDG_DATA_HOME`, `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, and `XDG_RUNTIME_DIR`, a private `dbus-run-session`, and a private headlessly unlocked `gnome-keyring-daemon`. The probe refuses to run unless those isolation markers are present, uses synthetic JSON payloads only, verifies `save`, `load`, `replace`, and `clear`, logs no secrets, and removes all temporary files and daemons on exit.

On macOS the step writes, reads and removes one item of the service `org.zatrix.SecretStoreTest` in the default keychain; CI makes a temporary keychain the default first. On Windows it uses a data root of its own below `%TEMP%`. Neither touches the item of the app. CI runs both.

The Synapse probe creates a room after initial remembered sign-in, sends a random marker using the [Matrix send endpoint](https://spec.matrix.org/latest/client-server-api/#put_matrixclientv3roomsroomidsendeventtypetxnid), verifies SQLite cache files contain no passwords or tokens, restarts `State` to verify automatic `Session.init` + `whoami` restoration with the same user and device, verifies logout clears saved credentials so the next start stays signed out, and tests registration with duplicate-username rejection. The fixture removes its temporary cache on exit.

Capture the offline workspace with `zig build run -- --preview --nanoui-snapshot=zig-out/rooms.png`. Add `--paper` for a light capture or `--nanoui-script=click:Engineering` to see the encrypted placeholder.
