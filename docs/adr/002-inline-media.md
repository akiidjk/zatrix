# 2. Play sound and video in the timeline

Accepted on 2026-12-25: step 1 of the recommendation, and step 2 for Linux. Step 2 for macOS and Windows follows on 2026-12-26. Facts were checked on 2026-12-25 against the sources linked below. What could not be checked is listed at the end.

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
| [libopus](https://github.com/xiph/opus) | BSD-3-Clause, royalty-free patent grants | v1.6.1, `22244de5a79bd1d6d623c32e72bf1954b56235be` | Opus packets | C sources, optional SIMD |
| [libogg](https://github.com/xiph/ogg) and [opusfile](https://github.com/xiph/opusfile) | BSD-3-Clause | v1.3.6, `be05b13e98b048f0b5a0f5fa8ce514d56db5f822` and v0.12, `a55c164e9891a9326188b7d4d216ec9a88373739` | Reading and seeking Ogg Opus from memory | About 7,800 lines of C without `opusurl`. Not proposed, see below. |
| [stb_vorbis](https://github.com/nothings/stb) | Public domain or MIT | `21866938dc8288aec83f31bb02e655a0d3847cd7` | Vorbis | One C file. Not proposed: Vorbis is rare here, and it is one more parser in C. |

miniaudio alone does not play voice messages. Its [security policy](https://github.com/mackron/miniaudio/blob/0.11.26/.github/SECURITY.md) says that security problems are handled in public and can take a while. That argues for its output part in the app and its decoders only behind isolation.

The systems do not replace this. Safari 18.4 [added Ogg with Opus and Vorbis on macOS 15.4](https://webkit.org/blog/16574/webkit-features-in-safari-18-4/), but that does not say that AVFoundation offers it to other apps, and older versions of macOS lack it.

Nothing in this table decodes AAC, so sound in `.m4a` files and the sound of most videos need a decoder of the system or another library. With step 2, `.m4a` files play on all three systems.

### Zig alternatives

Measured on 2026-12-25 on x86_64 Linux in ReleaseSafe, with generated audio and the official [RFC 8251](https://www.rfc-editor.org/rfc/rfc8251) vectors. Mutation runs changed 1 to 20 bytes, sometimes cut the file, and ran for 40 seconds.

[zig-audio](https://github.com/TLBtianhu/zig-audio) `2be29f762f1c51bfb21a9fa5920e3aa6edeacb8b` (MIT, no dependencies) is the only pure Zig library we found that decodes Opus. One author wrote it in three days. It cannot seek.

| Format | zig-audio | miniaudio or libopus |
| --- | --- | --- |
| Opus, 12 official vectors with `opus_compare` | 3 pass, 3 fail (03, 04, 06), 6 are refused. It refuses packets of more than 2 frames. | libopus passes the 6 that zig-audio decodes, at 100% |
| Opus, mutated, with page checksums repaired | 402 panics in 21,330 files, for example an index out of bounds in `src/opus_celt_pvq.zig:265` | No crash in 74,686 files, without sanitizers |
| MP3, MPEG-1 | Within 1 step of 16 bits of ffmpeg | The same, about 4 to 5 times as fast |
| MP3 at 24 kHz and below (MPEG-2 and 2.5) | Refused | Within 1 step |
| FLAC | Exact | Exact |
| WAV | Exact, or within 1 step from float. Refuses 64-bit float. | The same, with 64-bit float |
| Vorbis | Within 1 step | None |
| MP3, FLAC, WAV and Vorbis, mutated | No panic | MP3 and WAV: nothing found by the address and undefined behavior sanitizers. FLAC: signed overflow in the prediction, no memory error. Vorbis: none. |

- **Opus: libopus.** zig-audio refuses or distorts valid voice messages. We look again when it decodes packets with any number of frames, passes `opus_compare` on all 12 vectors, survives mutation with repaired checksums, and seeks.
- **Ogg: a reader of our own.** A prototype of 195 lines gave exactly the samples of opusfile for 14 files, with pre-skip, gain, trimming at the end, chained streams and packets of 60 to 120 ms. After seeking it was at least as close to a full decode. After a lost page the two differ. The reader now puts silence of the same length there, so everything after it keeps its time. It reads mono and stereo only and copies packets into a fixed buffer. [zigggoggg](https://github.com/haruki7049/zigggoggg) `e71fdb625ea40ff028f6c82c082cd44aa6da0c62` (MIT or Apache-2.0) covers pages and chaining but not seeking, pre-skip, gain or `OpusHead`, and it stops at the first damaged page. We would still write most of the reader. libopus is then the only C that sees Opus data.
- **MP3, FLAC and WAV: miniaudio**, in the helper only. It is needed for output anyway, plays the MP3 files that zig-audio refuses, and seeks. Zig builds C with overflow checks in Debug and ReleaseSafe, so a hostile FLAC file can stop the helper. That costs one clip, so the checks stay on for the decoders, in every mode. The part for the sound device runs in the app, where they would end the app, so it is compiled apart and without them.
- **Vorbis: still none.** If it is wanted, zig-audio is the first candidate, not stb_vorbis.
- **Output: miniaudio.** [zig-wsapi](https://github.com/jcollie/zig-wsapi) (MIT) is for Windows only. The [sysaudio of Mach](https://github.com/hexops/mach/tree/main/src/sysaudio) covers all three systems but is tied to the Zig version of Mach and would have to be ported and maintained here.
- **Upstream sources, not build wrappers.** `build.zig.zon` pins the upstream commit and `build.zig` compiles it, as for libwebp. [allyourcodebase/opus](https://github.com/allyourcodebase/opus) has the same libopus commit, but adds a build script of 978 lines from another party, with the encoder and options we do not need. [allyourcodebase/miniaudio](https://github.com/allyourcodebase/miniaudio) is still at 0.11.25.
- **Others.** Read, not run: [zigaudio](https://github.com/braheezy/zigaudio) decodes MP3, FLAC, WAV and Vorbis in Zig, but has no license file, so we may not use it. Its AAC is the C library FAAD2. [zflac](https://github.com/Senryoku/zflac) decodes only FLAC. [media-codecs](https://github.com/zigouat/media-codecs) decodes only VP8 and is unfinished, and [media-formats](https://github.com/zigouat/media-formats) reads MP4 and IVF. We found no H.264 or AAC decoder in pure Zig.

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

- [dav1d](https://code.videolan.org/videolan/dav1d) 1.5.5, `6c7bee685677fd997a431302be4fea8ea4017606`, BSD-2-Clause: AV1 only. Its assembly for x86 needs NASM. It also needs a demuxer.
- [pl_mpeg](https://github.com/phoboslab/pl_mpeg) `c871f2be022ece7ef4f64230b4fb8e1fb9eb6023`, MIT: MPEG-1 only, which nobody sends.
- [OpenH264](https://github.com/cisco/openh264) v2.6.0, `652bdb7719f30b52b08e506645a7322ff1b2cc6f`, BSD-2-Clause, C++: H.264. Its README names only Constrained Baseline, but the [release notes](https://github.com/cisco/openh264/blob/v2.6.0/RELEASES) list B-frames in the Main and High profiles since v2.0.0, and the [parser](https://github.com/cisco/openh264/blob/v2.6.0/codec/decoder/core/src/au_parser.cpp#L929) accepts Baseline, Main, Extended and High. It could therefore decode most videos from phones, though not 10-bit ones or HEVC. Cisco pays the patent fees only for [the binary that it distributes itself](https://www.openh264.org/BINARY_LICENSE.txt), under conditions. A copy that we compile is not covered.

B can play H.264, the same way on every system. It still needs an MP4 demuxer and an AAC decoder, neither of which is chosen here, and it leaves the patent question of H.264 and AAC to Zatrix. We would also own the updates of every parser. Removal is a matter of the build file.

## Isolation

Either way hostile media is parsed by C code. In the process of the app, one memory error reaches the access token, the crypto store and every open message. `src/Picture.zig` already has the answer for pictures on Linux: the app starts itself as a helper with limits on memory and time and talks to it over pipes. A media helper would get the bytes and return sound samples and BGRA frames, and only the app would open the sound device.

- It needs no dependency, and a crash costs one clip.
- Limits alone do not stop a helper from opening files or connections. That needs seccomp and Landlock on Linux, a sandbox profile on macOS, and a restricted token or AppContainer on Windows. Step 1 has all three, with a restricted token on Windows. [SECURITY.md](../../SECURITY.md#sound-from-other-people) says what each one denies and which are tested.
- A 1080p BGRA frame has 8 MB, so 30 frames a second are 250 MB/s. That may need shared memory or frames scaled to their size on the screen. The backend interface has no call for that size yet, so this is open.

## Recommendation

In three steps, each with its own approval and dependency PR:

1. **Voice messages and sound.** Add libopus and miniaudio, and write the Ogg reader in Zig. Decode in a helper process, and play from the app through miniaudio.
2. **Video with A**, in a sandboxed helper: GStreamer through `dlopen` with an explicit list of demuxers and decoders and no network or file elements, then AVFoundation, then Media Foundation. Not FFmpeg, because of its ABI. The sound of `.m4a` files on Linux is done. Decided on the way:
   - Sound and pictures of a video get separate helpers. A helper for the libraries of the system has its own argument and its own sandbox profile, and the one of step 1 keeps its stricter profile.
   - No pipeline: it needs threads, which the sandbox denies. The helper pushes the clip through single elements within one call.
   - No plugin registry. The helper loads each plugin by its path, before the sandbox closes.
   - For AAC the first of `avdec_aac`, `fdkaacdec` and `faad` that is installed.
   - Videos play on Linux too, in the conversation and over the whole window. H.264, HEVC, VP8, VP9 and AV1, each if the system has its decoder, with AAC or Opus. Only 8 bits with 4:2:0 chroma in BT.601 or BT.709. HDR, 10 bits and other formats are refused, as nothing here maps their colours.
   - Larger videos are scaled down, never refused for being too large up to 4096x2304. Colours, size and orientation are done by Zatrix, as the converter of GStreamer wants threads.
   - Out of view a video is heard but not decoded. Back in view it jumps to the picture of the clock. In a window that the system hides nothing is drawn, which has the same effect.
   - Frames go through the pipe and not through shared memory, in the size that is of use.
   - Limits for pictures at 1080p with 30 frames a second: 20 ms a frame on average, 500 ms to the first frame, 200 MiB for the helper and three decoded frames in the app.
   - Measured on one laptop with ReleaseSafe at full 1080p: H.264 19 ms a picture on average, HEVC 20.2 ms, which is just over the limit, and VP9 16 ms. H.264 in 720p takes 9 ms. The first picture came after 160 to 270 ms.
   - On macOS, VideoToolbox and AudioToolbox instead of AVFoundation. They are what AVFoundation decodes with, but take single packets. AVFoundation wants a URL. A resource loader delegate and an `AVMovie` from memory both failed in a spike, even without a sandbox, and its reader works through other processes, which `(deny default)` does not let the helper reach. So a reader of our own in Zig finds the packets of MP4 and MOV files. It is tested with 3,000 damaged files in every run.
   - The profile of the helper on macOS has no exception. A decoder that starts inside it fails: VideoToolbox looks up a service and opens a driver, and AudioToolbox loads a plug-in. After it has decoded one picture outside, it can open new sessions for H.264 and HEVC of any larger size inside. So the helper first decodes a black picture and a short tone that are part of Zatrix. That needs the video hardware: its software decoder starts a new connection for each session, and those are denied. Every Mac with Apple silicon has the hardware. It takes no video as small as 64x48, which then can only be saved.
   - Measured in ReleaseSafe in CI, on a virtual Mac with Apple silicon, at full 1080p and through the helper: H.264 and HEVC 11 ms a picture. The first picture came after 250 ms, and after a jump 80 to 100 ms. The helper took at most 52 MiB.
   - On Windows, the decoders of Media Foundation without its source reader. That one starts threads, which begin with the restricted token of the helper and may open nothing, so it failed with "access denied". The registry, which finds a decoder, is closed as well. So the helper loads `msmpeg2vdec.dll` for H.264 and `msauddecmft.dll` for AAC by name, decodes the same picture and tone with them before the sandbox closes, and then gives them the packets of our reader.
   - Measured the same way on Windows with H.264: 7 ms a picture on x86_64 and 5 ms on arm64. The first picture came after 380 and 460 ms, the latter close to the limit of 500. On x86_64 the helper took at most 135 MiB.
   - No HEVC on Windows: its decoder is an app of the Microsoft Store, which the helper cannot load this way. N editions of Windows have no Media Foundation without the Media Feature Pack. Both offer **Save as...**.
   - WebM plays only on Linux, as the systems of the others read no Matroska and we do not want another reader yet.
3. **Not B for now.** The reasons are the patents and the parsers we would have to maintain, not the coverage of OpenH264. If the same behavior on every system matters more, B with OpenH264 is the alternative to step 2, after legal advice and a choice of demuxer and AAC decoder. Reconsider dav1d if AV1 becomes common and systems lack it.

Until a step is there, and wherever a decoder is missing, the card says so and offers **Save as...**.

## Questions for approval

The answers: 1, 4 and 6 yes, 5 no. Question 2: the helper runs on all three systems from the first release. Question 3: yes, but GStreamer is for step 2, which is a separate change. Question 7: OpenH264 stays out.

1. May we add exactly the two dependencies below, compiled from upstream source as libwebp is, and write the Ogg reader ourselves?
2. Must decoding run in a helper process on all three systems from the first release, or may macOS and Windows start without a sandbox, or without sound, until theirs is designed?
3. May Zatrix load the GStreamer of the system at runtime for video on Linux, knowing its record of advisories, if it runs only in the sandboxed helper with a list of allowed elements?
4. Is it acceptable that a video plays on one machine and offers only **Save as...** on another?
5. Is Ogg Vorbis worth another parser? We propose no. zig-audio would be the candidate.
6. May AAC wait for step 2, so that step 1 plays voice messages, MP3, FLAC and WAV but not `.m4a`? We propose yes. The alternative is to approve an AAC decoder and an MP4 demuxer now.
7. Do you agree to leave out OpenH264 because of the patents, although it could decode most H.264 videos?

The approval covers these, and nothing else. Any other library needs its own, also one that these would load, such as the model that libopus can use to hide losses.

| Dependency | Revision | Hash for `build.zig.zon` | License |
| --- | --- | --- | --- |
| `git+https://github.com/xiph/opus` | v1.6.1, `22244de5a79bd1d6d623c32e72bf1954b56235be` | `N-V-__8AACFzKgFqLpjLjErvlhtptZ-SwhDnQETUyUCS8SEQ` | BSD-3-Clause, with royalty-free patent licenses |
| `git+https://github.com/mackron/miniaudio` | 0.11.26, `877ea4a7c2601c7b0f2a44e83dfac42e6470fea6` | `N-V-__8AAOYywgAhjsrAElPOjbuG-0yZyujq-XyG4tf353h2` | Public domain or MIT-0 |

## Not verified

- The sandbox on macOS outside CI, which runs it on arm64 with macOS 26.7.3 only. There it denied files, connections, listening, datagrams, new processes and signals to the app. A socket can be made, but not used for any of these. Its limits, x86_64 and other versions are not tested.
- The sandbox on Windows outside CI, which runs it on x86_64 with Windows Server 2025. There it denied files, the registry, sockets, new processes, access to the app, and more than 1 GiB of memory. The same tests passed once on Windows 11 on arm64. The clipboard, windows of others and named pipes are not tested. Sound does not play where a sandbox fails to start. Wine has no restricted tokens, so the helper refuses to run in it. With that check left out, Wine started the helper and decoded a clip, which says nothing about the sandbox.
- Sound from a real device. The tests use one that only keeps the time. By hand, clips played through a private PipeWire 1.6.12 with a null sink: pausing until the sink was suspended, and killing the server and starting it again three times. PipeWire does not tell clients that a sink is suspended. PulseAudio does, and was not tried.
- Videos and `.m4a` files on a real Mac. CI has a virtual one on arm64 with macOS 26.7.3, whose video hardware is that of its host behind another driver. Intel and older versions were not tried, nor what happens while other programs use all sessions of the hardware.
- `.m4a` files on aarch64 Linux, with HE-AAC, recorded by a real phone, or through a real sound device. All clips so far are AAC-LC made with ffmpeg.
- OpenH264 on Fedora decodes the clips of the tests, also after jumps, but no larger or real video was tried with it. No test in CI uses it.
- GStreamer 1.20 and 1.22 (Ubuntu 22.04, Debian 12) can leave out the last pictures of an MP4 file without sound, as their demuxer compares times of B-frames with the length in the wrong way. A clip of five pictures shows one. Later versions show all. Zatrix does not work around it.
- How smooth the interface is while a video plays on a real screen, and what the upload of its frames to the graphics card costs. Without a screen, building one frame of the window with a video over it takes 3 ms in a Debug build.
- That a minimized window gets no frames on every Linux desktop. Where it does, the video is decoded on.
- Videos from real phones and on aarch64 Linux. All clips so far were made with ffmpeg. A 4K video cannot be decoded in time on one thread and leaves pictures out.
- libopus and miniaudio compile with Zig 0.17.1 for Linux and Windows on x86_64 and aarch64, without SIMD, and in CI for macOS on arm64. CI also runs the decoders on macOS on arm64 and Windows on x86_64. On aarch64 Linux and Windows nothing was run. The size they add and SIMD builds are open, and dav1d was not compiled.
- Whether the differences in the Opus output of zig-audio can be heard. Nobody listened to it.
- How the decoders behave in longer fuzzing with coverage. 40 seconds of mutation only finds shallow errors, and checksums in FLAC stop most changes.
- Which formats people really send, and which H.264 profiles.
- How well OpenH264 decodes real videos in the Main and High profiles.
- HE-AAC on macOS and Windows. On macOS it may play without its highs, or be refused.
- An N edition of Windows. No test runs on one.
- Whether AVFoundation or Media Foundation read Ogg.
- Whether GStreamer writes temporary files or can be limited to a list of elements in every distribution, and how Flatpak or musl systems behave.
- Patent fees for H.264 and AAC. This is not legal advice.
- The cost of moving frames between processes, and how exact the sound clocks are.
