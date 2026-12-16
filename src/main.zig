const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

pub const panic = nanoui.panic;
pub const std_options = nanoui.std_options;
pub const std_options_debug_threaded_io = nanoui.std_options_debug_threaded_io;

pub fn main(init: nanoui.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Zatrix" });
    defer app.destroy();
    var state: State = .{};
    _ = try app.newWindow(.{
        .title = "Zatrix",
        .width = 800,
        .height = 540,
        .content = .{ .view = .init(&state, State.view) },
    });
    try app.run();
}

const State = struct {
    details: bool = false,

    fn view(self: *State, c: *ui.Context) void {
        const panel = ui.div(c).column().sizeFull().center().gap(12);
        defer panel.end();
        ui.text(c, "Zatrix", .{ .size = 28, .weight = .bold });
        ui.text(c, "Native desktop preview", .{ .color = c.theme.muted });
        if (self.details) {
            ui.text(c, "This preview runs offline. Matrix sign-in is not available yet.", .{});
        }
        if (ui.button(c, if (self.details) "Close" else "About this build", .{}).clicked) self.details = !self.details;
    }
};

test "build details open and close without a session" {
    var state: State = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&state, State.view), .{ .width = 800, .height = 540 });
    defer tester.deinit();
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("Zatrix"));
    try tester.clickText("About this build");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("This preview runs offline. Matrix sign-in is not available yet."));
    try tester.clickText("Close");
    tester.settle(0.2);
    try std.testing.expect(tester.hasText("About this build"));
    try std.testing.expect(!state.details);
}
