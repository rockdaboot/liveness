//! Thin wrappers over Linux system calls: time, logging, signals, running commands.
//!
//! Raw syscalls (`std.os.linux`) are used throughout, so the program needs no allocator and no
//! `std.Io` runtime. libc is linked only for `localtime_r` and `realpath`.

const std = @import("std");
const linux = std.os.linux;

const c = struct {
    const Tm = extern struct {
        sec: c_int,
        min: c_int,
        hour: c_int,
        mday: c_int,
        mon: c_int,
        year: c_int,
        wday: c_int,
        yday: c_int,
        isdst: c_int,
        gmtoff: c_long,
        zone: ?[*:0]const u8,
    };
    extern fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
    extern fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
};

pub const Error = error{Interrupted};

/// Set by the SIGINT handler; long waits return `error.Interrupted` once it is set.
var interrupted: std.atomic.Value(bool) = .init(false);

/// The environment passed to child processes; set once from `main`.
pub var environ: [*:null]const ?[*:0]const u8 = &.{null};

fn onSigint(_: linux.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

/// Make Ctrl-C end the program cleanly instead of killing it mid-syscall.
pub fn installSigint() void {
    const act: linux.Sigaction = .{
        .handler = .{ .handler = onSigint },
        .mask = linux.sigemptyset(),
        .flags = 0, // no SA_RESTART: blocking calls must return EINTR
    };
    _ = linux.sigaction(.INT, &act, null);
}

pub fn checkInterrupted() Error!void {
    if (interrupted.load(.acquire)) return error.Interrupted;
}

/// Seconds on the monotonic clock.
pub fn monotonic() f64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9;
}

pub fn sleep(seconds: f64) Error!void {
    if (!(seconds > 0)) return checkInterrupted();
    const deadline = monotonic() + seconds;
    while (true) {
        try checkInterrupted();
        const left = deadline - monotonic();
        if (left <= 0) return;
        var req: linux.timespec = .{
            .sec = @intFromFloat(@floor(left)),
            .nsec = @intFromFloat((left - @floor(left)) * 1e9),
        };
        _ = linux.nanosleep(&req, null);
    }
}

// ---- output ----------------------------------------------------------------------------------

fn writeAll(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => return,
        }
    }
}

/// Print `HH:MM:SS message` (local time) to stdout, unbuffered.
pub fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    var now: i64 = @intCast(ts.sec);
    var tm: c.Tm = undefined;
    var n: usize = 0;
    if (c.localtime_r(&now, &tm) != null) {
        const head = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2} ", .{ @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)), @as(u32, @intCast(tm.sec)) }) catch unreachable;
        n = head.len;
    }
    const msg = std.fmt.bufPrint(buf[n .. buf.len - 1], fmt, args) catch buf[n .. buf.len - 1];
    buf[n + msg.len] = '\n';
    writeAll(1, buf[0 .. n + msg.len + 1]);
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    writeAll(1, std.fmt.bufPrint(&buf, fmt, args) catch &buf);
}

pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    writeAll(2, std.fmt.bufPrint(&buf, fmt, args) catch &buf);
}

pub fn exit(status: u8) noreturn {
    linux.exit_group(status);
}

/// Print an error to stderr and exit with status 1.
pub fn die(comptime fmt: []const u8, args: anytype) noreturn {
    eprint(fmt ++ "\n", args);
    exit(1);
}

/// Like Python's `{:g}` for the short numbers used in messages: "3" for 3.0, "2.5" for 2.5.
pub fn fmtG(buf: []u8, v: f64) []const u8 {
    if (@abs(v) < 1e15 and v == @trunc(v)) return std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "?";
}

// ---- files -----------------------------------------------------------------------------------

/// Read a small file into `buf`; null if it cannot be opened or read.
pub fn readSmallFile(path: [:0]const u8, buf: []u8) ?[]u8 {
    const fd = openRead(path) orelse return null;
    defer _ = linux.close(fd);
    const rc = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    return buf[0..rc];
}

pub fn openRead(path: [*:0]const u8) ?i32 {
    const rc = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// The canonical absolute path of `path` (symlinks resolved), in `buf`; null on failure.
pub fn realpath(path: [*:0]const u8, buf: *[std.fs.max_path_bytes]u8) ?[:0]const u8 {
    const r = c.realpath(path, buf) orelse return null;
    return std.mem.sliceTo(r, 0);
}

// ---- child processes -------------------------------------------------------------------------

pub const Exit = struct {
    /// Exit status, or the negated signal number if the process was killed by a signal.
    code: i32,
    /// Bytes of stdout stored in the caller's buffer.
    len: usize = 0,
};

fn exitCode(status: i32) i32 {
    if (status & 0x7f == 0) return (status >> 8) & 0xff;
    return -(status & 0x7f);
}

fn reap(pid: i32) i32 {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, 0, null);
        if (linux.errno(rc) != .INTR) return status;
    }
}

/// execvp(3): search PATH unless `file` contains a slash. Returns only on failure.
fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) void {
    const name = std.mem.span(file);
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        _ = linux.execve(file, argv, environ);
        return;
    }
    var path: []const u8 = "/usr/local/bin:/usr/bin:/bin";
    var e = environ;
    while (e[0]) |entry| : (e += 1) {
        if (std.mem.startsWith(u8, std.mem.span(entry), "PATH=")) {
            path = std.mem.span(entry)["PATH=".len..];
            break;
        }
    }
    var dirs = std.mem.splitScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |dir| {
        const full = std.mem.printSentinel(&buf, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }, 0) catch continue;
        _ = linux.execve(full.ptr, argv, environ);
    }
}

fn devNull(flags: linux.O) i32 {
    const rc = linux.open("/dev/null", flags, 0);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
}

/// Run `argv`, capturing the start of its stdout into `out` (stderr is discarded). Returns null
/// if the process cannot be started or does not finish within `timeout` seconds (it is then killed).
pub fn runCapture(argv: [*:null]const ?[*:0]const u8, timeout: f64, out: []u8) Error!?Exit {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return null;
    }
    if (pid_rc == 0) {
        _ = linux.dup2(fds[1], 1);
        const null_fd = devNull(.{ .ACCMODE = .WRONLY });
        if (null_fd >= 0) _ = linux.dup2(null_fd, 2);
        execvp(argv[0].?, argv);
        linux.exit_group(127);
    }
    const pid: i32 = @intCast(pid_rc);
    _ = linux.close(fds[1]);
    defer _ = linux.close(fds[0]);

    var len: usize = 0;
    const deadline = monotonic() + timeout;
    var scratch: [256]u8 = undefined;
    while (true) {
        const left_ms: i32 = @intFromFloat(@max(0, @ceil((deadline - monotonic()) * 1000)));
        var pfd = [1]linux.pollfd{.{ .fd = fds[0], .events = linux.POLL.IN }};
        const pr = linux.poll(&pfd, 1, left_ms);
        switch (linux.errno(pr)) {
            .SUCCESS => {},
            .INTR => {
                if (interrupted.load(.acquire)) {
                    _ = linux.kill(pid, .KILL);
                    _ = reap(pid);
                    return error.Interrupted;
                }
                continue;
            },
            else => break,
        }
        if (pr == 0) { // timed out
            _ = linux.kill(pid, .KILL);
            _ = reap(pid);
            return null;
        }
        const n = linux.read(fds[0], &scratch, scratch.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break; // EOF: the child closed its stdout
        const take = @min(n, out.len - len);
        @memcpy(out[len..][0..take], scratch[0..take]);
        len += take;
    }
    return .{ .code = exitCode(reap(pid)), .len = len };
}

/// Run `command` with `/bin/sh -c`, stdout discarded, and wait for it. Null if it cannot be started.
pub fn runShell(command: [*:0]const u8) ?i32 {
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return null;
    if (pid_rc == 0) {
        const null_fd = devNull(.{ .ACCMODE = .WRONLY });
        if (null_fd >= 0) _ = linux.dup2(null_fd, 1);
        const argv = [_:null]?[*:0]const u8{ "sh", "-c", command };
        _ = linux.execve("/bin/sh", &argv, environ);
        linux.exit_group(127);
    }
    return exitCode(reap(@intCast(pid_rc)));
}

test "fmtG prints short numbers like Python's {:g}" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("3", fmtG(&buf, 3.0));
    try std.testing.expectEqualStrings("2.5", fmtG(&buf, 2.5));
    try std.testing.expectEqualStrings("30", fmtG(&buf, 30));
}

test "exit status decoding" {
    try std.testing.expectEqual(@as(i32, 0), exitCode(0));
    try std.testing.expectEqual(@as(i32, 3), exitCode(3 << 8));
    try std.testing.expectEqual(@as(i32, -9), exitCode(9)); // killed by SIGKILL
}

test "runCapture captures stdout and the exit status, and kills on timeout" {
    var out: [64]u8 = undefined;
    const echo = [_:null]?[*:0]const u8{ "sh", "-c", "echo hello; exit 3" };
    const r = (try runCapture(&echo, 5, &out)).?;
    try std.testing.expectEqual(@as(i32, 3), r.code);
    try std.testing.expectEqualStrings("hello\n", out[0..r.len]);

    const slow = [_:null]?[*:0]const u8{ "sh", "-c", "sleep 5" };
    try std.testing.expect((try runCapture(&slow, 0.2, &out)) == null);

    const missing = [_:null]?[*:0]const u8{"no-such-command-liveness"};
    const m = (try runCapture(&missing, 5, &out)).?;
    try std.testing.expectEqual(@as(i32, 127), m.code);
}
