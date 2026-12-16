# Zatrix

A native Matrix desktop client written in Zig with [NanoUI](https://github.com/justrach/nanoui/tree/v0.15.0). Licensed under [AGPL-3.0](LICENSE).

**Z0 · Offline technical preview.** Open a native window and toggle build information. No account, server connection, messaging or encryption is available yet. [matrix-sdk-zig](https://github.com/akiidjk/matrix-sdk-zig) will supply the protocol layer.

## Build and run

Use Zig 0.17.1 or the supported minimum 0.17.0. The first build fetches pinned dependencies. Linux needs GTK 3 or 4 and a working graphics context for the window. macOS needs the platform SDK. Windows targets Win32.

```sh
zig build
zig build run
zig build test
zig build ci
zig build ci -Doptimize=ReleaseSafe
```

The test runs without a display. For an offscreen render on Linux run `zig build run -- --nanoui-snapshot=zig-out/preview.png` after building.

[Architecture](ARCHITECTURE.md) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md) · [Features](docs/features.md) · [Tests](docs/testing.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)
