// SPDX-FileCopyrightText: 2026 Tim Rühsen
// SPDX-License-Identifier: MIT
//! Lock the screen when no face has been seen by the webcam for a while.
//!
//! Every --interval seconds the camera is opened, one frame is taken and the camera is closed
//! again (there is no permanent video stream); the frame is checked for a face (detection only,
//! not recognition). If no face is seen for --timeout seconds, --lock-cmd is run. While the
//! screen is locked the camera is not used and detection is paused until the screen is unlocked
//! again.
//!
//! The camera is found automatically (see --camera and --list-cameras).
//!
//! Startup fails (non-zero exit) if no camera can deliver a frame or the lock state cannot be
//! queried, so a broken setup is never mistaken for a working one. Once running, a camera that
//! is unavailable is retried (and searched for again) and never causes a lock.

const std = @import("std");
const detect = @import("detect");
const camera = @import("camera.zig");
const sys = @import("sys.zig");

// Frames are analysed at this width. The detector is scale-invariant, so smaller is cheaper;
// the minimum face size is relative to it (30 px of 320 == 60 px of 640).
const detect_width = 320;
const params: detect.Params = .{
    .min_size = 30,
    .scale_factor = 1.1, // 1.2 was measurably less reliable (69% vs 94% of frames with a face in view)
    .min_neighbors = 5,
};

// Same D-Bus service as the lock-state query; works without a logind session scope (e.g. from
// a systemd user service, where a bare `loginctl lock-session` has no session).
// --print-reply is required: without it dbus-send fires and forgets and kscreenlocker does not lock.
const default_lock_cmd = "dbus-send --session --print-reply --dest=org.freedesktop.ScreenSaver " ++
    "/ScreenSaver org.freedesktop.ScreenSaver.Lock";

const usage =
    \\usage: liveness [-h] [--camera CAMERA] [--interval INTERVAL] [--timeout TIMEOUT]
    \\                [--lock-cmd LOCK_CMD] [--list-cameras]
    \\
;

const help = usage ++
    \\
    \\Lock the screen when no face has been seen by the webcam for a while.
    \\
    \\Every --interval seconds the camera is opened, one frame is taken and the camera
    \\is closed again (there is no permanent video stream); the frame is checked for a
    \\face (detection only, not recognition). If no face is seen for --timeout
    \\seconds, --lock-cmd is run. While the screen is locked the camera is not used
    \\and detection is paused until the screen is unlocked again.
    \\
    \\The camera is found automatically (see --camera and --list-cameras).
    \\
    \\Startup fails (non-zero exit) if no camera can deliver a frame or the lock
    \\state cannot be queried, so a broken setup is never mistaken for a working one.
    \\Once running, a camera that is unavailable is retried (and searched for again)
    \\and never causes a lock.
    \\
    \\options:
    \\  -h, --help           show this help message and exit
    \\  --camera CAMERA      'auto' (default: first USB camera that delivers a frame), a number N
    \\                       for /dev/videoN, or a device path such as /dev/v4l/by-id/...
    \\  --interval INTERVAL  seconds between checks (default 3)
    \\  --timeout TIMEOUT    seconds without a face before locking (default 30)
    \\  --lock-cmd LOCK_CMD  shell command that locks the screen
    \\  --list-cameras       list usable cameras and exit
    \\
;

const Args = struct {
    camera: [:0]const u8 = "auto",
    interval: f64 = 3.0,
    timeout: f64 = 30.0,
    lock_cmd: [:0]const u8 = default_lock_cmd,
    list_cameras: bool = false,
};

fn argError(comptime fmt: []const u8, args: anytype) noreturn {
    sys.eprint(usage ++ "liveness: error: " ++ fmt ++ "\n", args);
    sys.exit(2);
}

fn parseArgs(it: *std.process.Args.Iterator) Args {
    var out: Args = .{};
    _ = it.skip(); // program name
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            sys.print("{s}", .{help});
            sys.exit(0);
        }
        if (std.mem.eql(u8, arg, "--list-cameras")) {
            out.list_cameras = true;
            continue;
        }
        // Options with a value: "--name value" or "--name=value".
        var name: []const u8 = arg;
        var value: ?[:0]const u8 = null;
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                name = arg[0..eq];
                value = arg[eq + 1 ..];
            }
        }
        const known = [_][]const u8{ "--camera", "--interval", "--timeout", "--lock-cmd" };
        for (known) |k| {
            if (!std.mem.eql(u8, name, k)) continue;
            const v = value orelse it.next() orelse argError("argument {s}: expected one argument", .{k});
            if (std.mem.eql(u8, k, "--camera")) {
                out.camera = v;
            } else if (std.mem.eql(u8, k, "--lock-cmd")) {
                out.lock_cmd = v;
            } else {
                const f = std.fmt.parseFloat(f64, v) catch argError("argument {s}: invalid float value: '{s}'", .{ k, v });
                if (!std.math.isFinite(f)) argError("argument {s}: invalid float value: '{s}'", .{ k, v });
                if (std.mem.eql(u8, k, "--interval")) out.interval = f else out.timeout = f;
            }
            break;
        } else argError("unrecognized arguments: {s}", .{arg});
    }
    return out;
}

// ---- screen lock state -----------------------------------------------------------------------

const get_active_argv = [_:null]?[*:0]const u8{
    "dbus-send",
    "--session",
    "--print-reply",
    "--dest=org.freedesktop.ScreenSaver",
    "/ScreenSaver",
    "org.freedesktop.ScreenSaver.GetActive",
};

/// True/false if the screen locker is/is not active; null if the state cannot be determined.
///
/// Uses org.freedesktop.ScreenSaver, which KDE Plasma implements.
fn screenLocked() sys.Error!?bool {
    var buf: [1024]u8 = undefined;
    const res = (try sys.runCapture(&get_active_argv, 5, &buf)) orelse return null;
    if (res.code != 0) return null;
    const out = buf[0..res.len];
    if (std.mem.indexOf(u8, out, "boolean true") != null) return true;
    if (std.mem.indexOf(u8, out, "boolean false") != null) return false;
    return null;
}

/// Poll until the lock state equals `locked`; false if `timeout` expired first.
///
/// An undeterminable state (null) never matches, so it is waited out like a mismatch.
fn waitFor(locked: bool, timeout: ?f64) sys.Error!bool {
    const deadline = if (timeout) |t| sys.monotonic() + t else null;
    while ((try screenLocked()) != locked) {
        if (deadline) |d| if (sys.monotonic() >= d) return false;
        try sys.sleep(1);
    }
    return true;
}

// ---- face detector ---------------------------------------------------------------------------

const FaceDetector = struct {
    auto: bool,
    /// An explicit camera is a device path, or a bare number meaning /dev/video<N>.
    explicit: camera.Path = .{},
    /// The camera that delivered the last frame.
    device: camera.Path = .{},
    have_device: bool = false,
    det: detect.Detector = .{},
    arena_buf: [64 * 1024]u8 = undefined,

    fn init(self: *FaceDetector, cam: []const u8) void {
        self.* = .{ .auto = std.mem.eql(u8, cam, "auto") };
        if (self.auto) return;
        const digits = cam.len > 0 and for (cam) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else true;
        var tmp: [32]u8 = undefined;
        const path = if (digits) std.fmt.bufPrint(&tmp, "/dev/video{s}", .{cam}) catch cam else cam;
        self.explicit.set(path) catch sys.die("camera path too long: {s}", .{cam});
    }

    /// Capture one frame from the first camera that delivers one; error.CameraError if none does.
    fn capture(self: *FaceDetector) camera.Error!void {
        var fba = std.heap.FixedBufferAllocator.init(&self.arena_buf);
        const a = fba.allocator();
        var tried: usize = 0;
        var first_error: [camera.max_path + 64]u8 = undefined;
        var first_error_len: usize = 0;

        // The search is repeated each time: a replugged camera may get a new number.
        var candidates: []const [:0]const u8 = &.{};
        var single: [1][:0]const u8 = undefined;
        if (self.auto) {
            candidates = camera.videoDevices(a) catch &.{};
            // The known-good one first, so the common case is a single open.
            if (self.have_device) {
                for (candidates, 0..) |c, i| {
                    if (self.device.eql(c)) {
                        std.mem.rotate([:0]const u8, @constCast(candidates[0 .. i + 1]), i);
                        break;
                    }
                }
            }
        } else {
            single[0] = self.explicit.get();
            candidates = &single;
        }
        for (candidates) |path| {
            camera.captureFrame(path, &self.det, detect_width) catch |e| switch (e) {
                error.Interrupted => return error.Interrupted,
                error.CameraError => {
                    if (tried == 0) {
                        const msg = camera.lastError();
                        first_error_len = @min(msg.len, first_error.len);
                        @memcpy(first_error[0..first_error_len], msg[0..first_error_len]);
                    }
                    tried += 1;
                    continue;
                },
            };
            self.device.set(path) catch continue;
            self.have_device = true;
            return;
        }
        if (self.auto) return fail("no usable camera found (tried {d} video devices)", .{tried});
        return fail("{s}", .{first_error[0..first_error_len]});
    }

    fn fail(comptime fmt: []const u8, args: anytype) camera.Error {
        return camera.fail(fmt, args);
    }

    fn facePresent(self: *FaceDetector) camera.Error!bool {
        try self.capture();
        const n = self.det.detect(params) catch return camera.fail("out of memory", .{});
        return n > 0;
    }
};

/// Print the video devices that deliver a frame, with names to pin one via --camera.
fn listCameras() sys.Error!usize {
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    var det: detect.Detector = .{};
    var found: usize = 0;
    var skipped: usize = 0;
    for (camera.videoDevices(a) catch &.{}) |path| {
        camera.captureFrame(path, &det, detect_width) catch |e| switch (e) {
            error.Interrupted => return error.Interrupted,
            error.CameraError => {
                skipped += 1;
                continue;
            },
        };
        found += 1;
        var name: [128]u8 = undefined;
        sys.print("{s}  {s}\n", .{ path, camera.deviceName(path, &name) });
        if (camera.stablePath(a, path) catch null) |stable| sys.print("    stable name: {s}\n", .{stable});
    }
    sys.print(
        "{d} usable camera(s); {d} other video node(s) deliver no frames (metadata nodes, raw MIPI sensors, busy devices)\n",
        .{ found, skipped },
    );
    return found;
}

/// Exit with an error unless the lock state is queryable and a camera yields a frame.
fn preflight(det: *FaceDetector) sys.Error!void {
    if ((try screenLocked()) == null) {
        sys.die(
            "error: cannot query the screen lock state via org.freedesktop.ScreenSaver " ++
                "(is dbus-send installed and a supported desktop, e.g. KDE Plasma, running?)",
            .{},
        );
    }
    _ = det.facePresent() catch |e| switch (e) { // a frame is required; a face is not
        error.Interrupted => return error.Interrupted,
        error.CameraError => sys.die("error: {s}; see --list-cameras and --camera (README)", .{camera.lastError()}),
    };
}

// ---- main loop -------------------------------------------------------------------------------

fn watch(args: Args) sys.Error!void {
    var det: FaceDetector = undefined;
    det.init(args.camera);
    try preflight(&det);

    var last_device: camera.Path = .{};
    var have_last_device = false;
    var num: [32]u8 = undefined;
    while (true) {
        if ((try screenLocked()) == true) { // also covers manual locks
            sys.log("screen locked, waiting for unlock", .{});
            _ = try waitFor(false, null);
            sys.log("screen unlocked", .{});
        }

        var last_seen = sys.monotonic();
        var camera_ok: ?bool = null; // null: not yet sampled; false: unavailable, retrying
        while (true) {
            const start = sys.monotonic();
            if ((try screenLocked()) == true) break; // locked by someone else (manual, idle timeout)
            var present: ?bool = null;
            if (det.facePresent()) |p| {
                present = p;
            } else |e| switch (e) {
                error.Interrupted => return error.Interrupted,
                error.CameraError => {
                    // Without a camera we know nothing, so never lock on that basis.
                    // Retry, and give a fresh grace period once it is back.
                    if (camera_ok != false) {
                        sys.log("{s}; retrying every {s}s, not locking while it is unavailable", .{ camera.lastError(), sys.fmtG(&num, args.interval) });
                        camera_ok = false;
                    }
                },
            }
            if (present) |p| {
                if (!have_last_device or !last_device.eql(det.device.get())) {
                    var name: [128]u8 = undefined;
                    sys.log("using camera {s} ({s})", .{ det.device.get(), camera.deviceName(det.device.get(), &name) });
                    last_device = det.device;
                    have_last_device = true;
                }
                if (camera_ok != true) {
                    sys.log("{s}", .{if (camera_ok == null) "watching" else "camera is back, watching"});
                    camera_ok = true;
                    last_seen = start;
                }
                if (p) {
                    last_seen = start;
                } else if (start - last_seen >= args.timeout) {
                    sys.log("no face for {s}s, locking", .{sys.fmtG(&num, args.timeout)});
                    if (sys.runShell(args.lock_cmd)) |rc| {
                        if (rc != 0) sys.log("lock command exited with status {d}", .{rc});
                    } else sys.log("cannot run lock command", .{});
                    break;
                }
            }
            try sys.sleep(@max(0.0, args.interval - (sys.monotonic() - start)));
        }

        if (!try waitFor(true, 10)) sys.log("screen did not report locked within 10s; resuming detection", .{});
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    sys.environ = @ptrCast(init.environ.block.slice.ptr);
    sys.installSigint();
    var it = init.args.iterate();
    const args = parseArgs(&it);

    if (args.list_cameras) {
        const n = listCameras() catch sys.exit(0);
        sys.exit(if (n > 0) 0 else 1);
    }
    watch(args) catch {}; // only error.Interrupted (Ctrl-C) gets here: a clean exit
}

test {
    _ = @import("detect");
    _ = @import("sys.zig");
}
