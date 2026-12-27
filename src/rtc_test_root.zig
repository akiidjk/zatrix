//! The tests of the call rooms, for `zig build test-rtc`.
comptime {
    _ = @import("rtc_rooms_test.zig");
    _ = @import("rtc_membership_test.zig");
    _ = @import("rtc_auth_test.zig");
    _ = @import("rtc_ui_test.zig");
}
