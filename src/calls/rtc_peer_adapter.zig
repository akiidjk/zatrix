//! The root of the object that `zatrix-rtc-peer` is linked with.
comptime {
    @export(&@import("PeerAdapter.zig").create, .{ .name = "zrtc_adapter_create" });
}
