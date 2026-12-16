# Desktop verification

Run `zig build check` for formatting and compilation and `zig build test` for the headless NanoUI test. Run `zig build ci` in Debug and with `-Doptimize=ReleaseSafe` for both. Dependencies must be available before offline testing. The initial interaction opens and dismisses build information without a display or account.

CI targets Linux, macOS and Windows. A green build on one runner does not verify every architecture, input method, GPU or screen reader. Test keyboard focus, IME, clipboard, scaling, text shaping and assistive technology on real desktops before claiming support.

As features land, add state tests, representative snapshots, SDK integration and end-to-end sessions with disposable users. Exercise switching rooms during sync, media loading above the viewport and incoming messages while reading history. Isolate live credentials from fork builds. Use deterministic clocks, bounded waits and regression cases for every reproduced bug. Never mask failures with retries.

Record hardware, build mode, display, dataset and cache state with benchmarks. Initial goals are a restored window under 500 ms, idle CPU under 1%, light session memory under 150 MB, 60 FPS scrolling, cached room changes under 50 ms and typing feedback within one frame. These are unverified targets.
