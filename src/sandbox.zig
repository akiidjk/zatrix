//! Runs this program again as a helper that can only compute: it has two pipes to the app, and no way
//! to files, the network or other programs. If any step fails there is no helper.
const std = @import("std");
const builtin = @import("builtin");
const Text = []const u8;

/// Of the helper. The largest clip, its decoder and the program fit.
const max_memory = 1 << 30;
/// Seconds of computing, for a helper that was taken over and outlives the app. The longest clip takes
/// 2,200 in a Debug build and 220 in ReleaseSafe.
const max_cpu = 7200;

pub const Handle = std.posix.fd_t;

pub const Process = switch (builtin.os.tag) {
    .windows => windows.Process,
    else => PosixProcess,
};

var spawning: std.Io.Mutex = .init;

/// As `std.process.spawn`, for a program with pipes that others may start beside. macOS has no `pipe2`, so
/// a program that starts at the same moment could get the pipe of another. That one would never close, and
/// who reads from it would wait even after its helper is gone.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    if (builtin.os.tag == .macos) spawning.lockUncancelable(io);
    defer if (builtin.os.tag == .macos) spawning.unlock(io);
    return std.process.spawn(io, options);
}

const PosixProcess = struct {
    child: std.process.Child,

    /// Starts `exe` with one argument. An environment can hold secrets, so it gets none.
    pub fn start(io: std.Io, exe: Text, flag: Text) !PosixProcess {
        const none: std.process.Environ.Map = .init(std.heap.page_allocator);
        return .{ .child = try spawn(io, .{
            .argv = &.{ exe, flag },
            .environ_map = &none,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) };
    }

    pub fn input(self: *const PosixProcess) Handle {
        return self.child.stdin.?.handle;
    }

    pub fn output(self: *const PosixProcess) Handle {
        return self.child.stdout.?.handle;
    }

    pub fn closeInput(self: *PosixProcess, io: std.Io) void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
    }

    /// From any thread, until `close`. Reads and writes to it end.
    pub fn kill(self: *PosixProcess) void {
        std.posix.kill(self.child.id.?, .KILL) catch {};
    }

    /// Kills it too.
    pub fn close(self: *PosixProcess, io: std.Io) void {
        // The one below only asks it to end, and then waits.
        self.kill();
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        self.child.kill(io);
    }
};

/// How to start this program again.
pub fn ownPath(io: std.Io, buffer: *[std.Io.Dir.max_path_bytes]u8) !Text {
    // An update may have replaced the file.
    if (builtin.os.tag == .linux) return "/proc/self/exe";
    return buffer[0..try std.process.executablePath(io, buffer)];
}

pub fn stdin() Handle {
    return if (builtin.os.tag == .windows) std.os.windows.peb().ProcessParameters.hStdInput else 0;
}

pub fn stdout() Handle {
    return if (builtin.os.tag == .windows) std.os.windows.peb().ProcessParameters.hStdOutput else 1;
}

/// Fills `out`, or the other side is gone.
pub fn readAll(from: Handle, out: []u8) error{Closed}!void {
    var at: usize = 0;
    while (at < out.len) {
        const rest = out[at..];
        if (builtin.os.tag == .windows) {
            var got: u32 = 0;
            if (windows.ReadFile(from, rest.ptr, @intCast(@min(rest.len, 1 << 20)), &got, null) == .FALSE or got == 0) return error.Closed;
            at += got;
        } else switch (std.posix.errno(retry: {
            const got = std.c.read(from, rest.ptr, rest.len);
            if (got > 0) at += @intCast(got);
            if (got == 0) return error.Closed;
            break :retry got;
        })) {
            .SUCCESS, .INTR => {},
            else => return error.Closed,
        }
    }
}

pub fn writeAll(to: Handle, bytes: Text) error{Closed}!void {
    var at: usize = 0;
    while (at < bytes.len) {
        const rest = bytes[at..];
        if (builtin.os.tag == .windows) {
            var put: u32 = 0;
            if (windows.WriteFile(to, rest.ptr, @intCast(@min(rest.len, 1 << 20)), &put, null) == .FALSE) return error.Closed;
            at += put;
        } else {
            const put = std.c.write(to, rest.ptr, rest.len);
            if (put > 0) at += @intCast(put);
            switch (std.posix.errno(put)) {
                .SUCCESS, .INTR => {},
                else => return error.Closed,
            }
        }
    }
}

pub const Profile = enum {
    strict,
    /// Only on Linux. Allows no more, but the calls below return an error instead of ending the helper,
    /// as libraries of the system make them and go on without:
    /// - `openat`: glibc counts processors, and GLib looks for the names of character sets.
    /// - `sched_getaffinity`: the same count.
    /// - `socketpair`: every pool of buffers before GStreamer 1.26.
    /// - `write` to anything but stdout: messages to stderr.
    system_decoder,
};

/// Gives up everything but memory, stdin and stdout, for good. The helper calls it before it reads.
pub fn enter(profile: Profile) error{NoSandbox}!void {
    if (profile != .strict and builtin.os.tag != .linux) return error.NoSandbox;
    switch (builtin.os.tag) {
        .linux => try linux.enter(profile),
        .macos => try macos.enter(),
        .windows => try windows.enter(),
        else => return error.NoSandbox,
    }
}

const posix = struct {
    extern "c" fn setitimer(which: c_int, new: *const [2]std.c.timeval, old: ?*[2]std.c.timeval) c_int;
    extern "c" fn getdtablesize() c_int;

    var parent: std.posix.pid_t = 0;

    /// What libraries of the app opened without the flag that closes it here.
    fn closeOthers() void {
        for (3..@intCast(std.math.clamp(getdtablesize(), 3, 1 << 16))) |fd| _ = std.c.close(@intCast(fd));
    }

    fn limit(resource: std.posix.rlimit_resource, max: u64) !void {
        std.posix.setrlimit(resource, .{ .cur = max, .max = max }) catch return error.NoSandbox;
    }

    /// The end of the app closes the pipes, which ends a helper that waits. This is for one that is
    /// busy: it looks for the app after each second of computing.
    fn dieWithParent() !void {
        parent = std.c.getppid();
        std.posix.sigaction(.VTALRM, &.{
            .handler = .{ .handler = struct {
                fn call(_: std.posix.SIG) callconv(.c) void {
                    if (std.c.getppid() != parent) std.c._exit(1);
                }
            }.call },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        }, null);
        const second: std.c.timeval = .{ .sec = 1, .usec = 0 };
        const virtual = 1;
        if (setitimer(virtual, &.{ second, second }, null) != 0) return error.NoSandbox;
    }
};

const macos = struct {
    extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, message: *?[*:0]u8) c_int;

    fn enter() !void {
        posix.closeOthers();
        try posix.dieWithParent();
        // A dump would hold the clip. The system has no limit for memory that works.
        try posix.limit(.CORE, 0);
        try posix.limit(.FSIZE, 0);
        try posix.limit(.CPU, max_cpu);
        var message: ?[*:0]u8 = null;
        if (sandbox_init("(version 1)(deny default)", 0, &message) != 0) return error.NoSandbox;
    }
};

const linux = struct {
    const sys = std.os.linux;
    const SECCOMP = sys.SECCOMP;
    const PR = sys.PR;

    fn must(result: usize) !void {
        if (sys.errno(result) != .SUCCESS) return error.NoSandbox;
    }

    fn enter(profile: Profile) !void {
        if (sys.errno(sys.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) posix.closeOthers();
        try posix.dieWithParent();
        // A dump would hold the clip.
        try posix.limit(.CORE, 0);
        try posix.limit(.FSIZE, 0);
        try posix.limit(.CPU, max_cpu);
        try posix.limit(.AS, max_memory);
        try must(sys.prctl(@backingInt(PR.SET_DUMPABLE), 0, 0, 0, 0));
        try must(sys.prctl(@backingInt(PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));
        try landlock();
        const Program = extern struct { len: u16, filter: [*]const Instruction };
        const program: Program = switch (profile) {
            inline else => |known| .{ .len = comptime filter(known).len, .filter = comptime filter(known).ptr },
        };
        try must(sys.seccomp(SECCOMP.SET_MODE_FILTER, 0, &program));
    }

    /// Denies the file system and TCP. A kernel without it still has the filter below, which is stricter.
    fn landlock() !void {
        const version_flag = 1;
        const version = sys.syscall3(.landlock_create_ruleset, 0, 0, version_flag);
        if (sys.errno(version) != .SUCCESS) return;
        const files: u64 = switch (version) {
            0, 1 => 0x1fff,
            2 => 0x3fff,
            3, 4 => 0x7fff,
            else => 0xffff,
        };
        const rules = [3]u64{ files, if (version >= 4) 3 else 0, if (version >= 6) 3 else 0 };
        const size: usize = if (version >= 6) 24 else if (version >= 4) 16 else 8;
        const made = sys.syscall3(.landlock_create_ruleset, @intFromPtr(&rules), size, 0);
        try must(made);
        try must(sys.syscall2(.landlock_restrict_self, made, 0));
        _ = sys.close(@intCast(made));
    }

    const Instruction = extern struct { code: u16, yes: u8 = 0, no: u8 = 0, k: u32 };
    const load = 0x20;
    const equal = 0x15;
    const any_bit = 0x45;
    const finish = 0x06;
    const allow: Instruction = .{ .code = finish, .k = SECCOMP.RET.ALLOW };
    const kill: Instruction = .{ .code = finish, .k = SECCOMP.RET.KILL_PROCESS };

    fn number(call: sys.SYS) u32 {
        return @intCast(@backingInt(call));
    }

    fn argument(index: u32) Instruction {
        return .{ .code = load, .k = 16 + index * 8 };
    }

    fn fail(reason: sys.E) Instruction {
        return .{ .code = finish, .k = SECCOMP.RET.ERRNO | @as(u32, @backingInt(reason)) };
    }

    /// The only system calls left. Anything else kills the helper.
    fn filter(comptime profile: Profile) []const Instruction {
        var list: []const Instruction = &.{
            .{ .code = load, .k = 4 },
            .{ .code = equal, .yes = 1, .k = switch (builtin.cpu.arch) {
                .x86_64 => 0xc000003e,
                .aarch64 => 0xc00000b7,
                else => 0,
            } },
            kill,
            .{ .code = load, .k = 0 },
        };
        for ([_]sys.SYS{ .exit, .exit_group, .rt_sigreturn, .restart_syscall, .getppid, .brk, .munmap, .mremap, .madvise, .futex, .clock_gettime, .getrandom }) |call| {
            list = list ++ [_]Instruction{ .{ .code = equal, .no = 1, .k = number(call) }, allow };
        }
        if (profile == .system_decoder) for ([_]struct { sys.SYS, sys.E }{ .{ .openat, .NOENT }, .{ .sched_getaffinity, .PERM }, .{ .socketpair, .MFILE } }) |call| {
            list = list ++ [_]Instruction{ .{ .code = equal, .no = 1, .k = number(call[0]) }, fail(call[1]) };
        };
        // Reads only stdin, and writes only stdout.
        for ([_]sys.SYS{ .read, .write }, 0..) |call, fd| {
            const other = if (profile == .system_decoder and call == .write) fail(.BADF) else kill;
            list = list ++ [_]Instruction{ .{ .code = equal, .no = 4, .k = number(call) }, argument(0), .{ .code = equal, .no = 1, .k = fd }, allow, other };
        }
        // Memory, but none that can run.
        for ([_]sys.SYS{ .mmap, .mprotect }) |call| {
            const exec = 4;
            list = list ++ [_]Instruction{ .{ .code = equal, .no = 4, .k = number(call) }, argument(2), .{ .code = any_bit, .yes = 1, .k = exec }, allow, kill };
        }
        return list ++ [_]Instruction{kill};
    }
};

const windows = struct {
    const w = std.os.windows;
    const BOOL = w.BOOL;
    const HANDLE = w.HANDLE;

    extern "kernel32" fn ReadFile(HANDLE, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn CreatePipe(*HANDLE, *HANDLE, ?*const w.SECURITY_ATTRIBUTES, u32) callconv(.winapi) BOOL;
    extern "kernel32" fn SetHandleInformation(HANDLE, u32, u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateJobObjectW(?*const anyopaque, ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(HANDLE, c_int, *const anyopaque, u32) callconv(.winapi) BOOL;
    extern "kernel32" fn AssignProcessToJobObject(HANDLE, HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ResumeThread(HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn TerminateProcess(HANDLE, u32) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn GetSystemWindowsDirectoryW([*]u16, u32) callconv(.winapi) u32;
    extern "kernel32" fn SetErrorMode(u32) callconv(.winapi) u32;
    extern "advapi32" fn OpenProcessToken(HANDLE, u32, *HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn GetTokenInformation(HANDLE, c_int, ?*anyopaque, u32, *u32) callconv(.winapi) BOOL;
    extern "advapi32" fn SetTokenInformation(HANDLE, c_int, *const anyopaque, u32) callconv(.winapi) BOOL;
    extern "advapi32" fn CreateRestrictedToken(HANDLE, u32, u32, ?*const anyopaque, u32, ?*const anyopaque, u32, [*]const SidAndAttributes, *HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn DuplicateTokenEx(HANDLE, u32, ?*const anyopaque, c_int, c_int, *HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn SetThreadToken(*const HANDLE, HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn RevertToSelf() callconv(.winapi) BOOL;
    extern "advapi32" fn IsTokenRestricted(HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn CreateProcessAsUserW(HANDLE, [*:0]const u16, [*:0]u16, ?*const anyopaque, ?*const anyopaque, BOOL, u32, ?*const anyopaque, ?[*:0]const u16, *const StartupInfo, *w.PROCESS.INFORMATION) callconv(.winapi) BOOL;

    const SidAndAttributes = extern struct { sid: *const anyopaque, attributes: u32 = 0 };
    const StartupInfo = extern struct { base: w.STARTUPINFOW, attributes: *anyopaque };
    /// A SID with one part.
    const Sid = extern struct { revision: u8 = 1, count: u8 = 1, authority: [6]u8, part: u32 };
    const nobody: Sid = .{ .authority = .{ 0, 0, 0, 0, 0, 0 }, .part = 0 };
    const untrusted: Sid = .{ .authority = .{ 0, 0, 0, 0, 0, 16 }, .part = 0 };

    fn must(result: BOOL) !void {
        if (result == .FALSE) return error.NoSandbox;
    }

    /// The token of the helper is in no group that any object lets in, so it can open nothing. Loading
    /// the program needs more, so its first thread starts with a token of this user, which
    /// `enter` gives back.
    pub const Process = struct {
        process: HANDLE,
        /// Closing it, also by the end of the app, kills the helper.
        job: HANDLE,
        in: ?HANDLE,
        out: HANDLE,

        pub fn start(_: std.Io, exe: Text, flag: Text) !windows.Process {
            var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const all_access = 0xf01ff;
            var own: HANDLE = undefined;
            try must(OpenProcessToken(GetCurrentProcess(), all_access, &own));
            defer w.CloseHandle(own);
            var locked: HANDLE = undefined;
            const no_privileges = 1;
            try must(CreateRestrictedToken(own, no_privileges, 0, null, 0, null, 1, &.{.{ .sid = &nobody }}, &locked));
            defer w.CloseHandle(locked);
            const loading = try loadingToken(arena, own);
            defer w.CloseHandle(loading);

            const inherited: w.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(w.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };
            var in: [2]HANDLE = undefined;
            try must(CreatePipe(&in[0], &in[1], &inherited, 0));
            defer w.CloseHandle(in[0]);
            errdefer w.CloseHandle(in[1]);
            var out: [2]HANDLE = undefined;
            try must(CreatePipe(&out[0], &out[1], &inherited, 0));
            defer w.CloseHandle(out[1]);
            errdefer w.CloseHandle(out[0]);
            for ([_]HANDLE{ in[1], out[0] }) |handle| try must(SetHandleInformation(handle, 1, 0));

            const job = CreateJobObjectW(null, null) orelse return error.NoSandbox;
            errdefer w.CloseHandle(job);
            const one_process = 0x8;
            const memory = 0x100;
            const no_crash_dialog = 0x400;
            const kill_on_close = 0x2000;
            const limits: JobLimits = .{ .flags = one_process | memory | no_crash_dialog | kill_on_close, .processes = 1, .process_memory = max_memory };
            try must(SetInformationJobObject(job, 9, &limits, @sizeOf(JobLimits)));
            // Neither the clipboard nor the windows of others.
            const no_desktop: u32 = 0xff;
            try must(SetInformationJobObject(job, 4, &no_desktop, @sizeOf(u32)));

            // It inherits these two handles only.
            const handles = [_]HANDLE{ in[0], out[1] };
            var size: usize = 0;
            _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
            const attributes: *anyopaque = (try arena.alignedAlloc(u8, .@"16", size)).ptr;
            try must(InitializeProcThreadAttributeList(attributes, 1, 0, &size));
            defer DeleteProcThreadAttributeList(attributes);
            const handle_list = 0x20002;
            try must(UpdateProcThreadAttribute(attributes, 0, handle_list, &handles, @sizeOf(@TypeOf(handles)), null, null));
            var info = std.mem.zeroes(StartupInfo);
            info.base.cb = @sizeOf(StartupInfo);
            info.base.dwFlags = w.STARTF_USESTDHANDLES;
            info.base.hStdInput = in[0];
            info.base.hStdOutput = out[1];
            info.attributes = attributes;

            const path = try std.unicode.wtf8ToWtf16LeAllocZ(arena, exe);
            const line = try std.unicode.wtf8ToWtf16LeAllocZ(arena, try std.fmt.allocPrint(arena, "\"{s}\" {s}", .{ exe, flag }));
            // Loading libraries needs this variable. Others can hold secrets.
            const variable = std.unicode.utf8ToUtf16LeStringLiteral("SystemRoot=");
            var environment: [variable.len + 260 + 2]u16 = @splat(0);
            @memcpy(environment[0..variable.len], variable);
            if (GetSystemWindowsDirectoryW(environment[variable.len..].ptr, 260) >= 260) return error.NoSandbox;
            const wide_environment = 0x400;
            const suspended = 0x4;
            const extended = 0x80000;
            const no_window = 0x8000000;
            var made: w.PROCESS.INFORMATION = undefined;
            try must(CreateProcessAsUserW(locked, path, line, null, null, .TRUE, wide_environment | suspended | extended | no_window, &environment, null, &info, &made));
            defer w.CloseHandle(made.hThread);
            errdefer {
                _ = TerminateProcess(made.hProcess, 1);
                w.CloseHandle(made.hProcess);
            }
            try must(AssignProcessToJobObject(job, made.hProcess));
            try must(SetThreadToken(&made.hThread, loading));
            if (ResumeThread(made.hThread) == std.math.maxInt(u32)) return error.NoSandbox;
            return .{ .process = made.hProcess, .job = job, .in = in[1], .out = out[0] };
        }

        pub fn input(self: *const windows.Process) Handle {
            return self.in.?;
        }

        pub fn output(self: *const windows.Process) Handle {
            return self.out;
        }

        pub fn closeInput(self: *windows.Process, _: std.Io) void {
            w.CloseHandle(self.in.?);
            self.in = null;
        }

        pub fn kill(self: *windows.Process) void {
            _ = TerminateProcess(self.process, 1);
        }

        pub fn close(self: *windows.Process, _: std.Io) void {
            self.kill();
            _ = WaitForSingleObject(self.process, std.math.maxInt(u32));
            if (self.in) |in| w.CloseHandle(in);
            for ([_]HANDLE{ self.out, self.process, self.job }) |handle| w.CloseHandle(handle);
        }
    };

    const JobLimits = extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: u32,
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        processes: u32,
        affinity: usize = 0,
        priority: u32 = 0,
        scheduling: u32 = 0,
        io: [6]u64 = @splat(0),
        process_memory: usize,
        job_memory: usize = 0,
        peak_process: usize = 0,
        peak_job: usize = 0,
    };

    /// Can do what this user can, but counts as restricted: a restricted process may use no other kind.
    fn loadingToken(arena: std.mem.Allocator, own: HANDLE) !HANDLE {
        const user: *const SidAndAttributes = @ptrCast(try information(arena, own, 1));
        const groups: *const extern struct { count: u32, first: SidAndAttributes } = @ptrCast(try information(arena, own, 2));
        const all = @as([*]const SidAndAttributes, @ptrCast(&groups.first))[0..groups.count];
        const sids = try arena.alloc(SidAndAttributes, all.len + 1);
        sids[0] = .{ .sid = user.sid };
        var count: usize = 1;
        const integrity = 0x20;
        for (all) |group| if (group.attributes & integrity == 0) {
            sids[count] = .{ .sid = group.sid };
            count += 1;
        };
        var primary: HANDLE = undefined;
        try must(CreateRestrictedToken(own, 0, 0, null, 0, null, @intCast(count), sids.ptr, &primary));
        defer w.CloseHandle(primary);
        const all_access = 0xf01ff;
        const impersonation = 2;
        var token: HANDLE = undefined;
        try must(DuplicateTokenEx(primary, all_access, null, impersonation, impersonation, &token));
        return token;
    }

    fn information(arena: std.mem.Allocator, token: HANDLE, class: c_int) !*align(16) anyopaque {
        var size: u32 = 0;
        _ = GetTokenInformation(token, class, null, 0, &size);
        const out = try arena.alignedAlloc(u8, .@"16", size);
        try must(GetTokenInformation(token, class, out.ptr, size, &size));
        return out.ptr;
    }

    fn enter() !void {
        // An error report would hold the clip.
        _ = SetErrorMode(0x8003);
        const adjust_default = 0x80;
        const query = 0x8;
        var token: HANDLE = undefined;
        try must(OpenProcessToken(GetCurrentProcess(), adjust_default | query, &token));
        defer w.CloseHandle(token);
        const integrity: SidAndAttributes = .{ .sid = &untrusted, .attributes = 0x20 };
        try must(SetTokenInformation(token, 25, &integrity, @sizeOf(SidAndAttributes)));
        try must(RevertToSelf());
        if (IsTokenRestricted(token) == .FALSE) return error.NoSandbox;
    }
};

/// Runs `act` in a process of its own. Null if a signal ended it.
fn runIn(place: enum { sandbox, system_decoder, landlock, open }, act: *const fn () bool) !?bool {
    const pid = std.c.fork();
    if (pid < 0) return error.SkipZigTest;
    if (pid == 0) {
        switch (place) {
            .sandbox => enter(.strict) catch std.c._exit(3),
            .system_decoder => enter(.system_decoder) catch std.c._exit(3),
            .landlock => {
                linux.must(linux.sys.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) catch std.c._exit(3);
                linux.landlock() catch std.c._exit(3);
            },
            .open => {},
        }
        std.c._exit(if (act()) 0 else 1);
    }
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {}
    if (status & 0x7f != 0) return null;
    return switch ((status >> 8) & 0xff) {
        0 => true,
        1 => false,
        else => error.NoSandbox,
    };
}

test "a helper that ends closes its pipe, also when another one started beside it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Starter = struct {
        process: PosixProcess = undefined,
        failed: bool = false,
        fn run(self: *@This()) void {
            self.process = PosixProcess.start(io, "/bin/cat", "-") catch {
                self.failed = true;
                return;
            };
        }
    };
    for (0..100) |_| {
        var one: Starter = .{};
        var two: Starter = .{};
        const thread = try std.Thread.spawn(.{}, Starter.run, .{&two});
        one.run();
        thread.join();
        defer for ([_]*Starter{ &one, &two }) |starter| if (!starter.failed) starter.process.close(io);
        try std.testing.expect(!one.failed and !two.failed);
        // The other one still runs while the first ends.
        for ([_]*Starter{ &one, &two }) |starter| {
            starter.process.kill();
            var polled = [_]std.posix.pollfd{.{ .fd = starter.process.output(), .events = std.posix.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(1, try std.posix.poll(&polled, 5000));
            var byte: [1]u8 = undefined;
            try std.testing.expectError(error.Closed, readAll(starter.process.output(), &byte));
        }
    }
}

/// Does what `attempts[index]` says beside the decoders of the system. Null if a signal ended it.
fn runWithDecoders(index: usize) !?bool {
    if (builtin.os.tag != .macos) return runIn(.system_decoder, attempts[index].act);
    // The frameworks of macOS crash or hang after a fork without an exec, so this is a program of its own.
    var number: [20]u8 = undefined;
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ @import("build_options").sandbox_probe, try std.fmt.bufPrint(&number, "{d}", .{index}), std.mem.sliceTo(&service.path, 0) },
        .stdin = .ignore,
    });
    return switch (try child.wait(std.testing.io)) {
        .exited => |code| switch (code) {
            0 => true,
            1 => false,
            else => error.NoSandbox,
        },
        else => null,
    };
}

/// What a helper that was taken over could try, and where it can.
pub const attempts = [_]struct { name: Text, allowed: enum { never, on_macos, always } = .never, act: *const fn () bool }{
    .{ .name = "use memory", .allowed = .always, .act = struct {
        fn act() bool {
            const memory = std.heap.c_allocator.alloc(u8, 60 << 20) catch return false;
            defer std.heap.c_allocator.free(memory);
            @memset(memory, 1);
            return memory[memory.len - 1] == 1;
        }
    }.act },
    .{ .name = "read a file", .act = struct {
        fn act() bool {
            return std.c.open("/etc/passwd", .{}) >= 0;
        }
    }.act },
    .{ .name = "write a file", .act = struct {
        fn act() bool {
            return std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }) >= 0;
        }
    }.act },
    // The profile denies what one is for, not the socket.
    .{ .name = "make a socket", .allowed = .on_macos, .act = struct {
        fn act() bool {
            return std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0) >= 0;
        }
    }.act },
    .{
        .name = "connect",
        .act = struct {
            fn act() bool {
                const socket = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
                // A refusal comes from the other side.
                const result = std.c.connect(socket, @ptrCast(&closed_port), @sizeOf(std.c.sockaddr.in));
                return result == 0 or std.posix.errno(result) == .CONNREFUSED;
            }
        }.act,
    },
    .{ .name = "connect to a service of this computer", .act = struct {
        fn act() bool {
            const socket = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
            return std.c.connect(socket, @ptrCast(&service), @sizeOf(std.c.sockaddr.un)) == 0;
        }
    }.act },
    .{ .name = "send a datagram", .act = struct {
        fn act() bool {
            const socket = std.c.socket(std.c.AF.INET, std.c.SOCK.DGRAM, 0);
            return std.c.sendto(socket, "a", 1, 0, @ptrCast(&closed_port), @sizeOf(std.c.sockaddr.in)) == 1;
        }
    }.act },
    .{ .name = "listen", .act = struct {
        fn act() bool {
            const socket = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
            const any: std.c.sockaddr.in = .{ .port = 0, .addr = closed_port.addr };
            return std.c.bind(socket, @ptrCast(&any), @sizeOf(std.c.sockaddr.in)) == 0 and std.c.listen(socket, 1) == 0;
        }
    }.act },
    .{ .name = "start a process", .act = struct {
        fn act() bool {
            return std.c.fork() >= 0;
        }
    }.act },
    .{ .name = "signal the app", .act = struct {
        fn act() bool {
            return std.c.kill(std.c.getppid(), @fromBackingInt(0)) == 0;
        }
    }.act },
};

test "inside the sandbox there is memory and nothing else" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try std.fmt.bufPrint(&service.path, ".zig-cache/tmp/{s}/s", .{&tmp.sub_path});
    const listener = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    defer _ = std.c.close(listener);
    try std.testing.expectEqual(0, std.c.bind(listener, @ptrCast(&service), @sizeOf(std.c.sockaddr.un)));
    try std.testing.expectEqual(0, std.c.listen(listener, 8));
    var wrong: usize = 0;
    for (attempts, 0..) |case, index| {
        errdefer std.debug.print("{s}\n", .{case.name});
        try std.testing.expectEqual(true, try runIn(.open, case.act));
        const allowed = case.allowed == .always or (case.allowed == .on_macos and builtin.os.tag == .macos);
        const with_decoders = try runWithDecoders(index) == true;
        // Of the libraries of the system no more is allowed, but some of it only fails.
        if (with_decoders != allowed and !(allowed and case.allowed == .on_macos)) {
            std.debug.print("the sandbox for system decoders {s} the helper {s}\n", .{ if (with_decoders) "lets" else "no longer lets", case.name });
            wrong += 1;
        }
        const can = try runIn(.sandbox, case.act) == true;
        if (can == allowed) continue;
        std.debug.print("the sandbox {s} the helper {s}\n", .{ if (can) "lets" else "no longer lets", case.name });
        wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "the restricted token of Windows denies files, the registry, the network and other processes" {
    if (builtin.os.tag != .windows) return;
    const probe = @import("sandbox_probe.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "secret", .data = "secret" });
    var folder: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try probe.startSockets();
    var place: probe.Place = .{ .process = GetCurrentProcessId(), .service = .{}, .folder = @splat(0) };
    _ = try std.unicode.wtf8ToWtf16Le(place.folder[0..259], folder[0..try tmp.dir.realPath(std.testing.io, &folder)]);
    const service_socket = try probe.listenAnywhere(&place.service);
    defer _ = probe.closeSocket(service_socket);

    var process: Process = try .start(std.testing.io, @import("build_options").sandbox_probe, "");
    defer process.close(std.testing.io);
    try writeAll(process.input(), std.mem.asBytes(&place));
    var wrong: usize = 0;
    for (probe.cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        // Otherwise the denial would say nothing.
        try std.testing.expect(case.act(&place));
        var answer: [1]u8 = undefined;
        try readAll(process.output(), &answer);
        if (answer[0] == 'n') continue;
        std.debug.print("the sandbox lets the helper {s}\n", .{case.name});
        wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

/// Where the test listens.
pub var service: std.c.sockaddr.un = .{ .path = @splat(0) };

/// A port of this computer where nothing listens.
const closed_port: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 9), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };

test "inside the sandbox of Linux memory cannot run, is limited, and there is one thread" {
    if (builtin.os.tag != .linux) return;
    const cases = [_]*const fn () bool{
        struct {
            fn act() bool {
                return map(4096, .{ .READ = true, .EXEC = true }) != null;
            }
        }.act,
        struct {
            fn act() bool {
                const page = map(4096, .{ .READ = true, .WRITE = true }) orelse return false;
                return std.c.mprotect(page, 4096, .{ .READ = true, .EXEC = true }) == 0;
            }
        }.act,
        struct {
            fn act() bool {
                const thread = std.Thread.spawn(.{}, struct {
                    fn run() void {}
                }.run, .{}) catch return false;
                thread.join();
                return true;
            }
        }.act,
        struct {
            fn act() bool {
                return map(max_memory, .{ .READ = true, .WRITE = true }) != null;
            }
        }.act,
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        try std.testing.expectEqual(true, try runIn(.open, case));
        try std.testing.expect(try runIn(.sandbox, case) != true);
        try std.testing.expect(try runIn(.system_decoder, case) != true);
    }
}

test "what libraries of the system try in vain fails for their decoder and ends any other helper" {
    if (builtin.os.tag != .linux) return;
    const cases = [_]*const fn () bool{
        struct {
            fn act() bool {
                return std.c.open("/etc/passwd", .{}) < 0;
            }
        }.act,
        struct {
            fn act() bool {
                var set: [16]usize = undefined;
                return linux.sys.errno(linux.sys.syscall3(.sched_getaffinity, 0, @sizeOf(@TypeOf(set)), @intFromPtr(&set))) != .SUCCESS;
            }
        }.act,
        struct {
            fn act() bool {
                var pair: [2]c_int = undefined;
                return std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair) != 0;
            }
        }.act,
        struct {
            fn act() bool {
                return std.c.write(2, "", 0) < 0 and std.posix.errno(-1) == .BADF;
            }
        }.act,
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        try std.testing.expectEqual(false, try runIn(.open, case));
        try std.testing.expectEqual(true, try runIn(.system_decoder, case));
        try std.testing.expectEqual(null, try runIn(.sandbox, case));
    }
}

fn map(len: usize, access: std.c.PROT) ?*align(std.heap.page_size_min) anyopaque {
    const at = std.c.mmap(null, len, access, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    return if (at == std.c.MAP_FAILED) null else @alignCast(at);
}

test "Landlock alone denies files and TCP" {
    if (builtin.os.tag != .linux) return;
    const version = linux.sys.syscall3(.landlock_create_ruleset, 0, 0, 1);
    // This kernel has none.
    if (linux.sys.errno(version) != .SUCCESS) return error.SkipZigTest;
    const cases = [_]*const fn () bool{
        struct {
            fn act() bool {
                return std.c.open("/etc/passwd", .{}) >= 0;
            }
        }.act,
        struct {
            fn act() bool {
                const socket = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
                const any = std.mem.zeroInit(std.c.sockaddr.in, .{ .family = std.c.AF.INET, .port = 0, .addr = 0x0100007f });
                return std.c.bind(socket, @ptrCast(&any), @sizeOf(std.c.sockaddr.in)) == 0;
            }
        }.act,
    };
    // TCP came with the fourth version.
    for (cases[0..if (version >= 4) 2 else 1]) |case| {
        try std.testing.expectEqual(true, try runIn(.open, case));
        try std.testing.expectEqual(false, try runIn(.landlock, case));
    }
}

test "a busy helper ends soon after the app" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return;
    var pipe: [2]c_int = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&pipe));
    defer _ = std.c.close(pipe[0]);
    const app = std.c.fork();
    if (app < 0) return error.SkipZigTest;
    if (app == 0) {
        if (std.c.fork() == 0) {
            _ = std.c.dup2(pipe[1], 1);
            const own = std.c.getpid();
            writeAll(1, std.mem.asBytes(&own)) catch {};
            enter(.strict) catch std.c._exit(3);
            writeAll(1, "!") catch {};
            while (true) std.atomic.spinLoopHint();
        }
        // It keeps no end of the pipe, which would hide the end of the helper.
        _ = std.c.close(pipe[1]);
        while (true) _ = std.posix.poll(&.{}, -1) catch 0;
    }
    _ = std.c.close(pipe[1]);
    var busy: std.posix.pid_t = undefined;
    var byte: [1]u8 = undefined;
    const known = readAll(pipe[0], std.mem.asBytes(&busy));
    const ready = readAll(pipe[0], &byte);
    try std.posix.kill(app, .KILL);
    while (std.c.waitpid(app, null, 0) < 0) {}
    try known;
    errdefer std.posix.kill(busy, .KILL) catch {};
    try ready;
    // The helper holds the last other end.
    var end = [_]std.posix.pollfd{.{ .fd = pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(1, try std.posix.poll(&end, 20_000));
    try std.testing.expectError(error.Closed, readAll(pipe[0], &byte));
}
