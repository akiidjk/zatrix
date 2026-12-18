# Zatrix

A native Matrix desktop client written in Zig with [NanoUI](https://github.com/justrach/nanoui/tree/v0.15.0). Licensed under [AGPL-3.0](LICENSE).

**Experimental Matrix sign-in.** Enter the trusted homeserver base URL, username or Matrix ID and password for a disposable test account. Zatrix checks for password support through [matrix-sdk-zig](https://github.com/akiidjk/matrix-sdk-zig) before submitting credentials. Use HTTPS except for local loopback tests.

Select **Create account** to register on a trusted homeserver. Enter a local username such as `alice` and a password. Add a registration token if the server requires one. Zatrix checks username availability when supported and signs in after registration. For email, CAPTCHA, terms or other verification steps, complete signup on the server's website.

Sign out before closing to revoke the session on the server. Closing the window discards the in-memory session locally. Account restoration, OAuth, messaging and encryption are unavailable in this preview.

## Appearance

Zatrix starts in Mono, a dark monochrome theme. Open **UI components** to try Paper or Cobalt and explore the controls. Run `zig build run -- --components` to open the catalog directly. The selection lasts until you quit.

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
