# 2. Play sound and video in the timeline

Proposed. Nothing here is approved: `src/MediaPlayer.zig` has the player, but its backend answers "unsupported", and no dependency was added. Facts were checked on 2026-12-25 against the sources linked below. What could not be checked is listed at the end.

## What has to play

- Voice messages. [MSC3245](https://github.com/matrix-org/matrix-spec-proposals/pull/3245) (open, not merged) defines them as Ogg files with Opus, suggested as 48 kHz mono at 24 kbit/s.
- Sound files: MP3, AAC in MP4, FLAC, WAV, Ogg Vorbis.
- Video: mostly H.264 with AAC in MP4, as phones record it, then VP8, VP9 or AV1 in WebM. This is an expectation, not a measurement.

Every byte comes from another person. In encrypted rooms the server cannot scan it either.

## Constraints

- Decrypted media stays in memory. A backend must read from memory and must not write a cache or a temporary file.
- Media must not make the decoder open other files or addresses. GStreamer fixed [local file disclosure through HLS and DASH manifests](https://gstreamer.freedesktop.org/security/) twice in 2026 (SA-2026-0097 and SA-2026-0107).
- Linux, macOS and Windows on x86_64 and aarch64, without a package that the user has to install before the app starts.

## Sound

| Option | License | Pinned revision | Covers | Cost |
| --- | --- | --- | --- | --- |
| [miniaudio](https://github.com/mackron/miniaudio) | Public domain or MIT-0 | 0.11.26, `877ea4a7c2601c7b0f2a44e83dfac42e6470fea6` | Output on all targets (WASAPI, Core Audio, PulseAudio, ALSA); WAV, FLAC and MP3 | One C file without dependencies. It loads the system sound library at runtime. |
| [libopus](https://github.com/xiph/opus) | BSD-3-Clause, royalty-free patent grants | v1.6.1, `a5d6c1b6f4e582df97390f9ac5c6e7c51cbffffe` | Opus packets | C sources, optional SIMD |
| [libogg](https://github.com/xiph/ogg) | BSD-3-Clause | v1.3.6, `db03f952b25717fd5c4938817c9290837a4ae1b2` | Ogg container | Two C files |
| [opusfile](https://github.com/xiph/opusfile) | BSD-3-Clause | v0.12, `0c237f414280000141a0fc0b21b17f12c8ae5ae0` | Reading and seeking Ogg Opus from memory | Needs libopus and libogg. Leave out `opusurl`, which needs OpenSSL. |
| [stb_vorbis](https://github.com/nothings/stb) | Public domain or MIT | `21866938dc8288aec83f31bb02e655a0d3847cd7` | Vorbis | One C file. Not proposed: Vorbis is rare here, and it is one more parser. |

miniaudio alone does not play voice messages. Its [security policy](https://github.com/mackron/miniaudio/blob/0.11.26/.github/SECURITY.md) says that security problems are handled in public and can take a while. That argues for its output part everywhere and its decoders only behind isolation.

The systems do not replace this. Apple has an Opus decoder, but we found no source that says its frameworks read the Ogg container.

## Video

### A. Pipelines of the system, loaded at runtime

GStreamer or FFmpeg on Linux, AVFoundation on macOS, Media Foundation on Windows. Without a decoder the card offers **Save as...**.

- License: GStreamer and FFmpeg are LGPL-2.1-or-later. A distribution can build FFmpeg with GPL parts, which makes [the whole library GPL](https://github.com/FFmpeg/FFmpeg/blob/n8.0/LICENSE.md). Zatrix would ship neither. The other two belong to the system.
- Revision: not ours to pin. FFmpeg changes its struct layouts with each major version, so every version needs its own bindings; the development machine has libavcodec 63. The `gstreamer-1.0` ABI is stable, which makes it the better one to load.
- Cost: none in the package, but three adapters, and coverage that differs between machines.
- Coverage: [Media Foundation](https://learn.microsoft.com/en-us/windows/win32/medfound/supported-media-formats-in-media-foundation) decodes H.264 and AAC. AVFoundation is expected to. On Linux it depends on installed plugins.
- Attack surface: the largest here. GStreamer published 114 advisories in 2026, many of them memory errors in the MP4 and Matroska demuxers and codec parsers. Fixes arrive with system updates, without a release of Zatrix.
- Removal: delete one adapter file per system.

### B. Decoders in the package

- [dav1d](https://code.videolan.org/videolan/dav1d) 1.5.5, `0218c8dd014e7aafe0e96c62a8fcb32eb67b5ac7`, BSD-2-Clause: AV1 only. Its assembly for x86 needs NASM. It also needs a demuxer.
- [pl_mpeg](https://github.com/phoboslab/pl_mpeg) `c871f2be022ece7ef4f64230b4fb8e1fb9eb6023`, MIT: MPEG-1 only, which nobody sends.
- [OpenH264](https://github.com/cisco/openh264), BSD-2-Clause: documents only Constrained Baseline as of v2.6.0 (`652bdb7719f30b52b08e506645a7322ff1b2cc6f`), which leaves out videos in the Main and High profiles. Cisco covers the patent fees only for the binary that it distributes itself.

B leaves out H.264, so most videos would still not play, while we would own the updates of every decoder. Removal is a matter of the build file.

## Isolation

Either way hostile media is parsed by C code. In the process of the app, one memory error reaches the access token, the crypto store and every open message. `src/Picture.zig` already has the answer for pictures on Linux: the app starts itself as a helper with limits on memory and time and talks to it over pipes. A media helper would get the bytes and return sound samples and BGRA frames, and only the app would open the sound device.

- It needs no dependency, and a crash costs one clip.
- Limits alone do not stop a helper from opening files or connections. That needs seccomp and Landlock on Linux, a sandbox profile on macOS, and a restricted token or AppContainer on Windows. Only Linux is designed so far.
- A 1080p BGRA frame has 8 MB, so 30 frames a second are 250 MB/s. That may need shared memory or frames scaled to their size on the screen.

## Recommendation

In three steps, each with its own approval and dependency PR:

1. **Voice messages and sound.** Vendor miniaudio, libogg, libopus and opusfile. Decode in a helper process, and play from the app through miniaudio.
2. **Video with A**, in the same helper: GStreamer through `dlopen` with an explicit list of demuxers and decoders and no network or file elements, then AVFoundation, then Media Foundation. Not FFmpeg, because of its ABI.
3. **No B.** Reconsider dav1d if AV1 becomes common and systems lack it.

Until a step is there, and wherever a decoder is missing, the card says so and offers **Save as...**.

## Questions for approval

1. May we vendor miniaudio 0.11.26, libogg v1.3.6, libopus v1.6.1 and opusfile v0.12 at the revisions above, compiled from source as libwebp is?
2. Must decoding run in a helper process on all three systems from the first release, or may macOS and Windows start without a sandbox, or without sound, until theirs is designed?
3. May Zatrix load the GStreamer of the system at runtime for video on Linux, knowing its record of advisories, if it runs only in the sandboxed helper with a list of allowed elements?
4. Is it acceptable that a video plays on one machine and offers only **Save as...** on another?
5. Is Ogg Vorbis worth another parser? We propose no.

## Not verified

- No library was compiled, for any target. SIMD builds of libopus and dav1d with the Zig build system are untested, as is the size they add.
- Which formats people really send, and which H.264 profiles.
- Whether AVFoundation or Media Foundation read Ogg, and which codecs Media Foundation has beyond H.264 and AAC without an extension from the Store.
- Whether GStreamer writes temporary files or can be limited to a list of elements in every distribution, and how Flatpak or musl systems behave.
- Patent fees for H.264 and AAC. This is not legal advice.
- The cost of moving frames between processes, and how exact the sound clocks are.
