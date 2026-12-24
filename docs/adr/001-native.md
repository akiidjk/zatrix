# 1. Use native NanoUI views

Accepted. Pin NanoUI 0.16.2 by commit and content hash. Use Zig views with native rendering and headless interactions. Exclude webviews and JavaScript from the application UI.

The preview proves a view can render and handle a click. Validate variable-height scrolling, Unicode composition and screen reader access separately on each target. The [toolkit platform table](https://github.com/justrach/nanoui/tree/v0.16.2#platforms) identifies gaps on Linux and Windows. Reproduce toolkit issues minimally and prefer upstream fixes over a permanent fork. Review upstream MIT and third-party notices when packaging binaries.
