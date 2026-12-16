# Release Procedure

Zatrix publishes native binaries for Linux, Windows, and macOS using GoReleaser and GitHub Actions (`.github/workflows/release.yml`).

- **Linux & Windows** (`x86_64`, `aarch64`): cross-compiled in `ReleaseSafe` mode by GoReleaser's Zig builder on `ubuntu-latest`.
- **macOS** (`arm64`, `amd64`): built in `ReleaseSafe` mode on `macos-latest` (required because `nanoui` links Apple system frameworks via Xcode SDK) and attached to the same GitHub Release and `checksums.txt`.

## Prerequisites

- Clean `main` branch with green CI.
- `zig` matching `minimum_zig_version` / CI version (`0.17.1`).
- `goreleaser` v2 installed locally for optional dry-runs.

## Step-by-Step Release

1. **Choose the version** following SemVer (e.g. `0.2.0` or `0.2.0-rc.1`). Pre-release tags (containing `-`) are automatically marked as GitHub pre-releases.
2. **Update version metadata** on a short-lived release branch (or `main` after approval):
   - Set `.version = "<VERSION>"` in `build.zig.zon`.
   - Move `Unreleased` notes under `## [v<VERSION>] - YYYY-MM-DD` in `CHANGELOG.md`.
3. **Verify locally**:
   ```sh
   zig build ci
   zig build ci -Doptimize=ReleaseSafe
   goreleaser check
   goreleaser release --snapshot --clean
   ```
   Inspect `dist/` to confirm archives and `checksums.txt` are generated cleanly.
4. **Commit and merge** to `main`:
   ```sh
   git commit -m "chore(release): prepare v<VERSION>"
   ```
5. **Tag and push** (triggers `.github/workflows/release.yml`):
   ```sh
   git tag -a v<VERSION> -m "Release v<VERSION>"
   git push origin main v<VERSION>
   ```
   The workflow verifies that the tag matches `build.zig.zon`, runs `zig build ci`, builds macOS archives, cross-compiles Linux and Windows binaries, generates `checksums.txt`, and publishes the GitHub Release.
6. **Post-release verification**:
   - Confirm all platform archives (`linux`, `windows`, `darwin` for `amd64` and `arm64`) and `checksums.txt` are present on the GitHub Release page.
   - Verify one downloaded archive against `checksums.txt` (`sha256sum -c`).
   - Bump `build.zig.zon` back to the next `-dev` version if desired.

## Dry-Run in CI

Trigger the **Release** workflow manually (`workflow_dispatch`) from GitHub Actions to run a full snapshot build across `ubuntu-latest` and `macos-latest` without publishing a release.

## Rollback

If a broken tag was pushed before publishing completes, cancel the workflow run, delete the tag locally and remotely (`git tag -d v<VERSION> && git push origin :refs/tags/v<VERSION>`), delete any draft/published GitHub Release, fix the issue, and cut a new patch version rather than reusing a published tag.
