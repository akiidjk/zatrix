# Release Procedure

Zatrix publishes archives with end-to-end encryption (`-Dcrypto=true`) and drawn formulas (`-Dmath=true`) for Linux, Windows and macOS through GitHub Actions (`.github/workflows/release.yml`).

The encryption library and the one for formulas (`native/ratex`) are Rust `cdylib`s that only build natively, so each target builds in `ReleaseSafe` mode on its own runner:

| Target | Runner | Archive |
| --- | --- | --- |
| Linux `x86_64` | `ubuntu-22.04` | `zatrix_<version>_linux_amd64.tar.gz` |
| Linux `aarch64` | `ubuntu-22.04-arm` | `zatrix_<version>_linux_arm64.tar.gz` |
| Windows `x86_64` | `windows-latest` | `zatrix_<version>_windows_amd64.zip` |
| Windows `aarch64` | `windows-11-arm` | `zatrix_<version>_windows_arm64.zip` |
| macOS Apple Silicon | `macos-latest` | `zatrix_<version>_darwin_arm64.tar.gz` |
| macOS Intel | `macos-15-intel` | `zatrix_<version>_darwin_amd64.tar.gz` |

Each archive holds the binary, the two libraries beside it (on macOS both are in `Zatrix.app`), `LICENSE`, `README.md` and `CHANGELOG.md`. `licenses` (`share/licenses` in the build) has the notices of NanoUI, the SDK, the Zig standard library, libwebp, libopus, miniaudio and the Unicode emoji data, which are part of the binary, and of the KaTeX fonts (SIL Open Font License), which are part of the library for formulas.

`licenses/rust` has the notices of the crates in each of the two libraries and of the standard library of Rust. The build collects them from `Cargo.lock` with `native/licenses/rust.zig`, for the target that it builds, so they need no update by hand. Some crates publish no license text. For those the text is in `native/licenses/texts`, taken from their repositories, and `zig build ci` with `-Dcrypto=true` or `-Dmath=true` fails for a crate without any. The notices of the standard library come with the toolchain of rustup.

To decode sound, Zatrix starts its own binary again with `--decode-sound`, so there is no second program to package. For MP4 and WebM files the arguments are `--decode-system-sound` and, for pictures, `--decode-system-video`. The helper needs what the binary needs to start: both libraries have to be found without environment variables such as `LD_LIBRARY_PATH`, because the helper gets none. A package that confines Zatrix must allow it to start itself and to add seccomp filters. On Linux, sound comes out through PulseAudio (also that of PipeWire) or ALSA, whose libraries are loaded when the first clip plays. Each job unpacks its archive, removes the build directories and renders one frame with the unpacked binary.

Linux archives are built on Ubuntu 22.04 and support glibc 2.35 or later. Each Linux job logs the newest glibc symbol version it needs. When GitHub retires those runners, a newer image raises this minimum: update this page and the release notes text.

On macOS, `.m4a` files, MP4 and MOV play with the VideoToolbox and AudioToolbox of the system, and on Windows with its Media Foundation. Nothing has to be installed, but for the N editions of Windows, which need the Media Feature Pack. Without it these files offer only **Save as...**. All these libraries are loaded at runtime: on Windows `mfplat.dll`, `msmpeg2vdec.dll` and `msauddecmft.dll`, only from the folder of the system.

### Desktop files on Linux

On Linux the build installs a desktop file, AppStream metadata and the icon in `share`, all named `org.zatrix.Zatrix`. The archives have them in `share` too, for packages to copy. `src/app_id.zig` gives windows and notifications the same ID. After a change to the files in `desktop`:

```sh
desktop-file-validate desktop/org.zatrix.Zatrix.desktop
appstreamcli validate desktop/org.zatrix.Zatrix.metainfo.xml
```

The desktop file offers Zatrix for `matrix:` links. The archive alone registers nothing: that takes a package, or a copy of the file in `~/.local/share/applications` with `zatrix` in the `PATH`.

### Packages for Linux

`packaging/nfpm.yaml` describes the `.deb` and the `.rpm`. The release workflow makes both from the unpacked archive with [nfpm](https://nfpm.goreleaser.com), and installs them in a container of Ubuntu 22.04 and one of Fedora. The files go to `/usr/lib/zatrix`, with a link in `/usr/bin`. Zatrix loads GTK and all below at runtime, so a new library of the system has to be added to the dependencies by hand.

There is no package repository: a user installs each new version by hand.

`packaging/aur/PKGBUILD` is for `zatrix-bin` in the AUR, which is **not published yet**. After a release, set `pkgver`, then:

```sh
updpkgsums && makepkg -si && namcap PKGBUILD ./*.pkg.tar.zst
makepkg --printsrcinfo > .SRCINFO
```

The two files go to the repository of the AUR. Until `updpkgsums` ran, the checksums match no file and the build fails. A version such as `0.2.0-rc.1` cannot be a `pkgver`, so only full releases go there.

### Flatpak

`packaging/flatpak/build.sh` makes a `.flatpak` from the unpacked archive, and the release workflow installs and runs it. The runtime of GNOME has GTK, the codecs, libnice and the dictionaries, so nothing has to be installed beside it. When GNOME ends the support of that runtime, about a year after its release, raise `runtime-version` in the manifest.

The app reaches the network, the screen, the sound, and all devices, as Flatpak has no permission for cameras alone. It reaches no files but those that the user picks. Its data is in `~/.var/app/org.zatrix.Zatrix`, so it does not share a session with another Zatrix on the same system.

A user installs each new version by hand, as there is no repository. **The manifest is not for Flathub**, which asks for a build from source and a manifest written by hand, so do not submit this one there.

### The app for macOS

`packaging/macos/bundle.sh` makes `Zatrix.app` from an installed build, on macOS only. Its `Info.plist` offers Zatrix for `matrix:` links and gives the reason for the microphone, without which macOS ends an app that records. After a change of the logo, draw `Zatrix.icns` again with `packaging/macos/icon.sh`.

The app has an ad-hoc signature, which names nobody. macOS therefore blocks the first start, until the user allows it in the settings. The signature also differs in each version, so the Keychain may ask again after an update.

`packaging/homebrew/zatrix.rb` is a cask, which is **not published yet**. It needs a tap of its own, such as a repository `homebrew-tap`, as the official one takes only apps that pass Gatekeeper. After a release, set `version` and both checksums from `checksums.txt`, and copy the file to `Casks` of the tap. The release workflow installs and removes the cask with the archive it just made.

### The installer for Windows

`packaging/windows/zatrix.iss` describes the installer, made with Inno Setup, which the runners of GitHub have. The release workflow makes it from the unpacked archive, installs it, runs Zatrix and removes it. It installs for the current user, without an administrator, and offers Zatrix for `matrix:` links without taking them from another program. Removing it leaves `%LOCALAPPDATA%\zatrix`, with the messages and keys.

The icon, the version and the manifest in `zatrix.exe` come from `zatrix.rc` and `zatrix.manifest` beside it. After a change of the logo, draw `zatrix.ico` again with `packaging/windows/icon.sh`.

The installer is not signed, so SmartScreen warns before it starts.

### Optional packages on Linux

`.m4a` files play with GStreamer 1.x, which is loaded at runtime from the plugin folder beside `libgstreamer-1.0.so.0`. Without it, or without one of the plugins `isomp4`, `audioconvert`, `audioresample` and a decoder for AAC (`libav`, `fdkaac` or `faad`), these files offer only **Save as...**.

Spelling needs `libenchant-2.so.2`, also loaded at runtime, and a dictionary for the language, for example of Hunspell. Without them, the settings say that spelling is not checked.

Videos need the same way, as far as installed, `matroska` for WebM, `opus` for its sound, `libav` for H.264 and HEVC, or `openh264` with `videoparsersbad` for H.264 alone, `vpx` for VP8 and VP9, and `dav1d` or `aom` for AV1. The packages below have all but AV1, which is in `gstreamer1.0-plugins-bad` or `gst-plugins-bad`. On Fedora, H.264 needs `gstreamer1-plugin-openh264`.

Calls need `webrtcbin` of GStreamer and libnice, in the same way. Without them, the devices are listed and each call ends at once with a message. The packages are `gstreamer1.0-plugins-bad` and `gstreamer1.0-nice` on Debian and Ubuntu, `gstreamer1-plugins-bad-free` and `libnice-gstreamer1` on Fedora, `gst-plugins-bad` and `libnice` on Arch, beside those below. Only those of Arch were tried.

Sharing the screen needs `xdg-desktop-portal` with the backend of the desktop and `pipewiresrc`: the package `gstreamer1.0-pipewire` on Debian and Ubuntu, `pipewire-gstreamer` on Fedora, `gst-plugin-pipewire` on Arch. X11 without such a portal needs `ximagesrc` of `gst-plugins-good`. Without them, a call goes on and says that the screen is not shared.

A package can recommend, but need not require:

| Distribution | Packages |
| --- | --- |
| Debian, Ubuntu | `gstreamer1.0-plugins-base`, `gstreamer1.0-plugins-good`, `gstreamer1.0-libav` |
| Fedora | `gstreamer1-plugins-base`, `gstreamer1-plugins-good`, `gstreamer1-plugins-bad-free` |
| Arch | `gst-plugins-base-libs`, `gst-plugins-good`, `gst-libav` |

## Known gaps

- Only the Linux archives have calls, with `zatrix-rtc-peer` beside the binary, where Zatrix looks for it. macOS and Windows are built with `-Dcalls=off`, the default there. No archive has media for the calls of rooms: `zatrix-rtc-sfu` with the adapter in `native/rtc/livekit` is made by no default build, and nothing starts it yet.
- macOS and Windows binaries are not signed or notarized.
- `Zatrix.app` started and opened a `matrix:` link on a runner of GitHub (arm64), without the quarantine of a download. Notifications, the microphone and the first start of a download were never tried on macOS.

## Prerequisites

- Clean `main` branch with green CI.
- `zig` matching `minimum_zig_version` / CI version (`0.17.1`).
- Rust via `rustup`. The SDK pins the toolchain.

## Step-by-Step Release

1. **Choose the version** following SemVer (e.g. `0.2.0` or `0.2.0-rc.1`). Pre-release tags (containing `-`) are automatically marked as GitHub pre-releases.
2. **Update version metadata** on a short-lived release branch (or `main` after approval):
   - Set `.version = "<VERSION>"` in `build.zig.zon`.
   - Move `Unreleased` notes under `## [v<VERSION>] - YYYY-MM-DD` in `CHANGELOG.md`.
3. **Verify locally**:
   ```sh
   zig build ci
   zig build ci -Doptimize=ReleaseSafe
   zig build ci -Dcrypto=true
   zig build ci -Dcrypto=true -Doptimize=ReleaseSafe
   ```
4. **Commit and merge** to `main`:
   ```sh
   git commit -m "chore(release): prepare v<VERSION>"
   ```
5. **Tag and push** (triggers `.github/workflows/release.yml`):
   ```sh
   git tag -a v<VERSION> -m "Release v<VERSION>"
   git push origin main v<VERSION>
   ```
   The workflow verifies that the tag matches `build.zig.zon`, runs `zig build ci` with and without encryption, builds and checks the six archives, writes `checksums.txt`, attests the files and publishes the GitHub Release with generated notes. Tags containing `-` become pre-releases.
6. **Post-release verification**:
   - Confirm all platform archives (`linux`, `windows`, `darwin` for `amd64` and `arm64`) and `checksums.txt` are present on the GitHub Release page.
   - Verify one downloaded archive against `checksums.txt` (`sha256sum -c`).
   - Bump `build.zig.zon` back to the next `-dev` version if desired.

## Dry-Run in CI

Trigger the **Release** workflow manually (`workflow_dispatch`) from GitHub Actions to build and check all six archives without publishing. They stay attached to the run for 7 days.

## Rollback

If a broken tag was pushed before publishing completes, cancel the workflow run, delete the tag locally and remotely (`git tag -d v<VERSION> && git push origin :refs/tags/v<VERSION>`), delete any draft/published GitHub Release, fix the issue, and cut a new patch version rather than reusing a published tag.
