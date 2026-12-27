//! Shows timestamps the way the user chose. The server gives milliseconds of UTC.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const Inbox = @import("Inbox.zig");
const Text = []const u8;
const Clock = @This();

pub const Zone = enum { local, utc };
pub const Hours = enum { h24, h12 };

zone: Zone = .local,
hours: Hours = .h24,

/// The day of a timestamp, counted from 1970-01-01 in the zone shown.
pub fn day(self: Clock, ms: u64) u64 {
    return Inbox.utcDay(self.shifted(ms));
}

pub fn date(self: Clock, c: *ui.Context, days: u64) Text {
    var buf: [14]u8 = undefined;
    const text = Inbox.formatUtcDate(days, &buf);
    return c.print("{s}", .{if (self.zone == .utc) text else text[0..10]});
}

/// The time of day. A message without a timestamp keeps its own text.
pub fn time(self: Clock, c: *ui.Context, m: Inbox.Message) Text {
    return if (m.timestamp_ms) |ms| self.at(c, ms) else c.print("{s}{s}", .{ m.time, if (self.zone == .utc) " UTC" else "" });
}

pub fn at(self: Clock, c: *ui.Context, ms: u64) Text {
    const suffix = if (self.zone == .utc) " UTC" else "";
    const minutes = self.shifted(ms) / 60_000;
    const hour = minutes / 60 % 24;
    return switch (self.hours) {
        .h24 => c.print("{d:0>2}:{d:0>2}{s}", .{ hour, minutes % 60, suffix }),
        .h12 => c.print("{d}:{d:0>2} {s}{s}", .{ if (hour % 12 == 0) 12 else hour % 12, minutes % 60, if (hour < 12) "AM" else "PM", suffix }),
    };
}

fn shifted(self: Clock, ms: u64) u64 {
    if (self.zone == .utc) return ms;
    return @intCast(@max(0, @as(i64, @intCast(@min(ms, std.math.maxInt(i64) / 2))) + localOffset(ms) * 1000));
}

/// C's `struct tm`. Some systems have more fields at the end.
const Fields = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, rest: [64]u8 };
extern "c" fn localtime_r(seconds: *const i64, out: *Fields) ?*Fields;
extern "c" fn _localtime64_s(out: *Fields, seconds: *const i64) c_int;

/// Seconds that local time is ahead of UTC then, which changes with daylight saving. 0 if unknown.
fn localOffset(ms: u64) i64 {
    // The last second of the year 9999, after which Windows refuses.
    const seconds: i64 = @intCast(@min(ms / 1000, 253_402_300_799));
    var t: Fields = undefined;
    if (builtin.os.tag == .windows) {
        if (_localtime64_s(&t, &seconds) != 0) return 0;
    } else if (localtime_r(&seconds, &t) == null) return 0;
    const month = @as(i64, t.mon) + 1;
    const year = @as(i64, t.year) + 1900 - @intFromBool(month <= 2);
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const doy = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + t.mday - 1;
    const days = era * 146_097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719_468;
    return days * 86_400 + @as(i64, t.hour) * 3600 + @as(i64, t.min) * 60 + t.sec - seconds;
}

test "local time is a plausible, whole number of minutes away from UTC, also across years" {
    for ([_]u64{ 0, 951_782_400_000, 1_700_000_000_000, 1_751_328_000_000, 1_798_761_599_000, std.math.maxInt(u64) }) |ms| {
        const offset = localOffset(ms);
        try std.testing.expect(@abs(offset) <= 15 * 3600);
        const local: Clock = .{};
        _ = local.day(ms);
    }
    // Today's zones are whole minutes.
    try std.testing.expectEqual(0, @rem(localOffset(1_798_761_599_000), 60));
}
