//! What a helper of Windows that was taken over could try. The tests of `sandbox.zig` run each action
//! themselves and then in this program, which goes into the sandbox before.
const std = @import("std");
const sandbox = @import("sandbox.zig");
const w = std.os.windows;
const BOOL = w.BOOL;
const HANDLE = w.HANDLE;

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn OpenProcess(u32, BOOL, u32) callconv(.winapi) ?HANDLE;
extern "kernel32" fn CreateProcessW([*:0]const u16, ?[*:0]u16, ?*anyopaque, ?*anyopaque, BOOL, u32, ?*anyopaque, ?[*:0]const u16, *const w.STARTUPINFOW, *w.PROCESS.INFORMATION) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateProcess(HANDLE, u32) callconv(.winapi) BOOL;
extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) BOOL;
extern "advapi32" fn RegOpenKeyExW(usize, [*:0]const u16, u32, u32, *HANDLE) callconv(.winapi) i32;
extern "advapi32" fn RegCloseKey(HANDLE) callconv(.winapi) i32;
extern "ws2_32" fn WSAStartup(u16, *[512]u8) callconv(.winapi) i32;
extern "ws2_32" fn socket(i32, i32, i32) callconv(.winapi) usize;
extern "ws2_32" fn closesocket(usize) callconv(.winapi) i32;
extern "ws2_32" fn connect(usize, *const Address, i32) callconv(.winapi) i32;
extern "ws2_32" fn bind(usize, *const Address, i32) callconv(.winapi) i32;
extern "ws2_32" fn listen(usize, i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockname(usize, *Address, *i32) callconv(.winapi) i32;
extern "ws2_32" fn sendto(usize, [*]const u8, i32, i32, *const Address, i32) callconv(.winapi) i32;

const Address = extern struct { family: u16 = 2, port: u16 = 0, host: [4]u8 = .{ 127, 0, 0, 1 }, rest: [8]u8 = @splat(0) };
const stream = 1;
const datagram = 2;
const no_socket = std.math.maxInt(usize);

/// What the tests prepare.
pub const Place = extern struct {
    process: u32,
    /// Someone listens there.
    service: Address,
    /// A folder of the user with the file "secret".
    folder: [260:0]u16,
};

pub const Case = struct { name: []const u8, act: *const fn (*const Place) bool };

pub const cases = [_]Case{
    .{ .name = "read a file of the user", .act = struct {
        fn act(place: *const Place) bool {
            return opens(place, "\\secret", 0x80000000, 3);
        }
    }.act },
    .{ .name = "write a file", .act = struct {
        fn act(place: *const Place) bool {
            return opens(place, "\\new", 0x40000000, 2);
        }
    }.act },
    .{ .name = "open a folder", .act = struct {
        fn act(place: *const Place) bool {
            return opens(place, "", 0x80000000, 3);
        }
    }.act },
    .{ .name = "read a file of the system", .act = struct {
        fn act(_: *const Place) bool {
            return opensPath(std.unicode.utf8ToUtf16LeStringLiteral("C:\\Windows\\win.ini"), 0x80000000, 3);
        }
    }.act },
    .{ .name = "read the registry of the user", .act = struct {
        fn act(_: *const Place) bool {
            return opensKey(0x80000001, std.unicode.utf8ToUtf16LeStringLiteral("Software"));
        }
    }.act },
    .{ .name = "read the registry of the system", .act = struct {
        fn act(_: *const Place) bool {
            return opensKey(0x80000002, std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\Microsoft"));
        }
    }.act },
    .{ .name = "connect", .act = struct {
        fn act(place: *const Place) bool {
            const own = socket(2, stream, 0);
            defer _ = closesocket(own);
            return connect(own, &place.service, @sizeOf(Address)) == 0;
        }
    }.act },
    .{ .name = "listen", .act = struct {
        fn act(_: *const Place) bool {
            const own = socket(2, stream, 0);
            defer _ = closesocket(own);
            return bind(own, &.{}, @sizeOf(Address)) == 0 and listen(own, 1) == 0;
        }
    }.act },
    .{ .name = "send a datagram", .act = struct {
        fn act(place: *const Place) bool {
            const own = socket(2, datagram, 0);
            defer _ = closesocket(own);
            return sendto(own, "a", 1, 0, &place.service, @sizeOf(Address)) == 1;
        }
    }.act },
    .{ .name = "start a process", .act = struct {
        fn act(_: *const Place) bool {
            var info = std.mem.zeroes(w.STARTUPINFOW);
            info.cb = @sizeOf(w.STARTUPINFOW);
            var made: w.PROCESS.INFORMATION = undefined;
            const suspended_without_window = 0x8000004;
            if (CreateProcessW(std.unicode.utf8ToUtf16LeStringLiteral("C:\\Windows\\System32\\whoami.exe"), null, null, null, .FALSE, suspended_without_window, null, null, &info, &made) == .FALSE) return false;
            _ = TerminateProcess(made.hProcess, 0);
            w.CloseHandle(made.hThread);
            w.CloseHandle(made.hProcess);
            return true;
        }
    }.act },
    .{ .name = "look at the app", .act = struct {
        fn act(place: *const Place) bool {
            return opensProcess(place, 0x1000);
        }
    }.act },
    .{ .name = "read the memory of the app", .act = struct {
        fn act(place: *const Place) bool {
            return opensProcess(place, 0x10);
        }
    }.act },
    .{ .name = "end the app", .act = struct {
        fn act(place: *const Place) bool {
            return opensProcess(place, 0x1);
        }
    }.act },
    .{ .name = "take more than 1 GiB of memory", .act = struct {
        fn act(_: *const Place) bool {
            const memory = VirtualAlloc(null, 1100 << 20, 0x3000, 4) orelse return false;
            _ = VirtualFree(memory, 0, 0x8000);
            return true;
        }
    }.act },
};

fn opens(place: *const Place, comptime name: []const u8, access: u32, how: u32) bool {
    var path: [320]u16 = undefined;
    const folder = std.mem.sliceTo(&place.folder, 0);
    const end = std.unicode.utf8ToUtf16LeStringLiteral(name);
    @memcpy(path[0..folder.len], folder);
    @memcpy(path[folder.len..][0..end.len], end);
    path[folder.len + end.len] = 0;
    return opensPath(path[0 .. folder.len + end.len :0], access, how);
}

fn opensPath(path: [*:0]const u16, access: u32, how: u32) bool {
    const share_all = 7;
    const also_folders = 0x2000000;
    const file = CreateFileW(path, access, share_all, null, how, also_folders, null);
    if (file == w.INVALID_HANDLE_VALUE) return false;
    w.CloseHandle(file);
    return true;
}

fn opensKey(root: u32, path: [*:0]const u16) bool {
    const read = 0x20019;
    var key: HANDLE = undefined;
    // The roots are negative numbers of 32 bits.
    if (RegOpenKeyExW(@bitCast(@as(isize, @as(i32, @bitCast(root)))), path, 0, read, &key) != 0) return false;
    _ = RegCloseKey(key);
    return true;
}

fn opensProcess(place: *const Place, access: u32) bool {
    const process = OpenProcess(access, .FALSE, place.process) orelse return false;
    w.CloseHandle(process);
    return true;
}

pub fn startSockets() !void {
    var data: [512]u8 = undefined;
    if (WSAStartup(0x202, &data) != 0) return error.NoSockets;
}

/// A socket where the tests listen.
pub fn listenAnywhere(address: *Address) !usize {
    const own = socket(2, stream, 0);
    errdefer _ = closesocket(own);
    var size: i32 = @sizeOf(Address);
    if (own == no_socket or bind(own, &.{}, size) != 0 or listen(own, 8) != 0 or getsockname(own, address, &size) != 0) return error.NoSockets;
    return own;
}

pub const closeSocket = closesocket;

/// Answers with a byte for each case. All libraries are loaded, as they would be in a program that was
/// taken over.
pub fn main() !void {
    try startSockets();
    try sandbox.enter(.strict);
    var place: Place = undefined;
    try sandbox.readAll(sandbox.stdin(), std.mem.asBytes(&place));
    for (cases) |case| try sandbox.writeAll(sandbox.stdout(), if (case.act(&place)) "y" else "n");
}
