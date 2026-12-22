//! V4L2 camera access: find video devices, take one frame, release the camera.
//!
//! Frames are requested as YUYV 640x480 and only the luma (Y) channel is used, so there is
//! nothing to decode. A camera that cannot deliver YUYV is reported as unusable.

const std = @import("std");
const linux = std.os.linux;
const detect = @import("detect");
const sys = @import("sys.zig");

pub const Error = error{
    /// The camera could not be opened or read (unplugged, busy, suspended, ...). See `lastError`.
    CameraError,
    Interrupted,
};

const warmup_frames = 3; // frames taken after opening, so auto-exposure can settle; the last is used
const frame_timeout_ms = 10_000;
const buffer_count = 2;
const want_width = 640;
const want_height = 480;

var error_buf: [512]u8 = undefined;
var error_len: usize = 0;

/// The message belonging to the last `error.CameraError`.
pub fn lastError() []const u8 {
    return error_buf[0..error_len];
}

pub fn fail(comptime fmt: []const u8, args: anytype) Error {
    const msg = std.fmt.bufPrint(&error_buf, fmt, args) catch error_buf[0..error_buf.len];
    error_len = msg.len;
    return error.CameraError;
}

// ---- V4L2 ABI (linux/videodev2.h, 64-bit layout) ---------------------------------------------

const buf_type_video_capture = 1;
const memory_mmap = 1;
const field_any = 0;
const cap_video_capture = 0x00000001;
const cap_streaming = 0x04000000;
const cap_device_caps = 0x80000000;
const buf_flag_error = 0x00000040;
const pix_fmt_yuyv = std.mem.readInt(u32, "YUYV", .little);

const Capability = extern struct {
    driver: [16]u8,
    card: [32]u8,
    bus_info: [32]u8,
    version: u32,
    capabilities: u32,
    device_caps: u32,
    reserved: [3]u32,
};

const PixFormat = extern struct {
    width: u32,
    height: u32,
    pixelformat: u32,
    field: u32,
    bytesperline: u32,
    sizeimage: u32,
    colorspace: u32,
    priv: u32,
    flags: u32,
    ycbcr_enc: u32,
    quantization: u32,
    xfer_func: u32,
};

const Format = extern struct {
    type: u32,
    fmt: extern union { pix: PixFormat, raw: [200]u8, _align: u64 },
};

const RequestBuffers = extern struct {
    count: u32,
    type: u32,
    memory: u32,
    capabilities: u32,
    flags: u8,
    reserved: [3]u8,
};

const Buffer = extern struct {
    index: u32,
    type: u32,
    bytesused: u32,
    flags: u32,
    field: u32,
    timestamp_sec: i64,
    timestamp_usec: i64,
    timecode: [16]u8,
    sequence: u32,
    memory: u32,
    m: extern union { offset: u32, userptr: c_ulong, planes: usize, fd: i32 },
    length: u32,
    reserved2: u32,
    request_fd: i32,
};

comptime {
    std.debug.assert(@sizeOf(Capability) == 104);
    std.debug.assert(@sizeOf(PixFormat) == 48);
    std.debug.assert(@sizeOf(Format) == 208);
    std.debug.assert(@sizeOf(RequestBuffers) == 20);
    std.debug.assert(@sizeOf(Buffer) == 88);
}

const IOCTL = linux.IOCTL;
const VIDIOC_QUERYCAP = IOCTL.IOR('V', 0, Capability);
const VIDIOC_S_FMT = IOCTL.IOWR('V', 5, Format);
const VIDIOC_REQBUFS = IOCTL.IOWR('V', 8, RequestBuffers);
const VIDIOC_QUERYBUF = IOCTL.IOWR('V', 9, Buffer);
const VIDIOC_QBUF = IOCTL.IOWR('V', 15, Buffer);
const VIDIOC_DQBUF = IOCTL.IOWR('V', 17, Buffer);
const VIDIOC_STREAMON = IOCTL.IOW('V', 18, c_int);
const VIDIOC_STREAMOFF = IOCTL.IOW('V', 19, c_int);

fn xioctl(fd: i32, request: u32, arg: anytype) linux.E {
    while (true) {
        const e = linux.errno(linux.ioctl(fd, request, @intFromPtr(arg)));
        if (e != .INTR) return e;
    }
}

// ---- capture ---------------------------------------------------------------------------------

/// Open the camera at `path`, take one frame, release the camera. The luma of the frame, scaled
/// to at most `detect_width` pixels wide, is left in `det.gray`.
pub fn captureFrame(path: [:0]const u8, det: *detect.Detector, detect_width: u32) Error!void {
    const open_rc = linux.open(path, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return fail("cannot open camera {s}", .{path});
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var cap: Capability = undefined;
    if (xioctl(fd, VIDIOC_QUERYCAP, &cap) != .SUCCESS) return fail("cannot open camera {s} (not a V4L2 device)", .{path});
    const caps = if (cap.capabilities & cap_device_caps != 0) cap.device_caps else cap.capabilities;
    if (caps & cap_video_capture == 0 or caps & cap_streaming == 0)
        return fail("cannot open camera {s} (not a video capture device)", .{path});

    var fmt: Format = std.mem.zeroes(Format);
    fmt.type = buf_type_video_capture;
    fmt.fmt.pix.width = want_width;
    fmt.fmt.pix.height = want_height;
    fmt.fmt.pix.pixelformat = pix_fmt_yuyv;
    fmt.fmt.pix.field = field_any;
    if (xioctl(fd, VIDIOC_S_FMT, &fmt) != .SUCCESS) return fail("cannot read from camera {s} (VIDIOC_S_FMT)", .{path});
    const pix = fmt.fmt.pix;
    if (pix.pixelformat != pix_fmt_yuyv) return fail("cannot read from camera {s} (no YUYV format)", .{path});
    if (pix.width == 0 or pix.height == 0 or pix.bytesperline < pix.width * 2)
        return fail("cannot read from camera {s} (bad frame geometry)", .{path});

    var req = std.mem.zeroes(RequestBuffers);
    req.count = buffer_count;
    req.type = buf_type_video_capture;
    req.memory = memory_mmap;
    if (xioctl(fd, VIDIOC_REQBUFS, &req) != .SUCCESS or req.count < 2 or req.count > 8)
        return fail("cannot read from camera {s} (VIDIOC_REQBUFS)", .{path});

    var maps: [8][]align(std.heap.page_size_min) u8 = undefined;
    var mapped: usize = 0;
    defer for (maps[0..mapped]) |m| {
        _ = linux.munmap(m.ptr, m.len);
    };
    for (0..req.count) |i| {
        var b = std.mem.zeroes(Buffer);
        b.index = @intCast(i);
        b.type = buf_type_video_capture;
        b.memory = memory_mmap;
        if (xioctl(fd, VIDIOC_QUERYBUF, &b) != .SUCCESS) return fail("cannot read from camera {s} (VIDIOC_QUERYBUF)", .{path});
        const rc = linux.mmap(null, b.length, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, b.m.offset);
        if (linux.errno(rc) != .SUCCESS) return fail("cannot read from camera {s} (mmap)", .{path});
        maps[i] = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(rc))[0..b.length];
        mapped += 1;
    }
    for (0..req.count) |i| try queue(fd, @intCast(i), path);

    var type_arg: c_int = buf_type_video_capture;
    if (xioctl(fd, VIDIOC_STREAMON, &type_arg) != .SUCCESS) return fail("cannot read from camera {s} (VIDIOC_STREAMON)", .{path});
    defer _ = xioctl(fd, VIDIOC_STREAMOFF, &type_arg);

    // Take `warmup_frames` frames; the buffer of the last one stays ours until we are done.
    var held: ?u32 = null;
    var last: Buffer = undefined;
    for (0..warmup_frames) |_| {
        if (held) |h| try queue(fd, h, path);
        last = try dequeue(fd, path);
        held = last.index;
    }
    if (last.flags & buf_flag_error != 0 or last.bytesused < pix.bytesperline * pix.height)
        return fail("cannot read from camera {s} (incomplete frame)", .{path});

    if (last.index >= req.count or maps[last.index].len < pix.bytesperline * pix.height)
        return fail("cannot read from camera {s} (buffer smaller than the frame)", .{path});
    const frame = maps[last.index][0 .. pix.bytesperline * pix.height];
    const dw: u32 = @min(pix.width, detect_width);
    const dh: u32 = if (pix.width > detect_width) pix.height * detect_width / pix.width else pix.height;
    det.setSize(dw, dh) catch return fail("out of memory", .{});
    detect.resizeArea(frame, pix.width, pix.height, pix.bytesperline, 2, det.gray, dw, dh);
}

fn queue(fd: i32, index: u32, path: []const u8) Error!void {
    var b = std.mem.zeroes(Buffer);
    b.index = index;
    b.type = buf_type_video_capture;
    b.memory = memory_mmap;
    if (xioctl(fd, VIDIOC_QBUF, &b) != .SUCCESS) return fail("cannot read from camera {s} (VIDIOC_QBUF)", .{path});
}

/// Wait for the next frame and take its buffer from the driver.
fn dequeue(fd: i32, path: []const u8) Error!Buffer {
    const deadline = sys.monotonic() + frame_timeout_ms / 1000.0;
    while (true) {
        var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
        const left: i32 = @intFromFloat(@max(0, @ceil((deadline - sys.monotonic()) * 1000)));
        switch (linux.errno(linux.poll(&pfd, 1, left))) {
            .SUCCESS => {},
            .INTR => {
                try sys.checkInterrupted();
                continue;
            },
            else => return fail("cannot read from camera {s} (poll)", .{path}),
        }
        if (pfd[0].revents & linux.POLL.IN == 0) {
            if (sys.monotonic() >= deadline) return fail("cannot read from camera {s} (timeout)", .{path});
            if (pfd[0].revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0)
                return fail("cannot read from camera {s} (poll error)", .{path});
            continue;
        }
        var b = std.mem.zeroes(Buffer);
        b.type = buf_type_video_capture;
        b.memory = memory_mmap;
        switch (xioctl(fd, VIDIOC_DQBUF, &b)) {
            .SUCCESS => return b,
            .AGAIN => continue,
            else => return fail("cannot read from camera {s} (VIDIOC_DQBUF)", .{path}),
        }
    }
}

// ---- finding cameras -------------------------------------------------------------------------

pub const max_path = 256;

/// A fixed-size, NUL-terminated path.
pub const Path = struct {
    buf: [max_path + 1]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Path, s: []const u8) error{PathTooLong}!void {
        if (s.len > max_path) return error.PathTooLong;
        @memcpy(self.buf[0..s.len], s);
        self.buf[s.len] = 0;
        self.len = s.len;
    }

    pub fn get(self: *const Path) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    pub fn eql(self: *const Path, s: []const u8) bool {
        return std.mem.eql(u8, self.buf[0..self.len], s);
    }
};

/// Names in directory `path`, allocated from `a`.
fn listDir(a: std.mem.Allocator, path: [*:0]const u8) std.mem.Allocator.Error![][:0]const u8 {
    var names: std.ArrayList([:0]const u8) = .empty;
    const rc = linux.open(path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return names.items;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."))
                try names.append(a, try a.dupeSentinel(u8, name, 0));
            off += ent.reclen;
        }
    }
    return names.items;
}

const Candidate = struct { path: [:0]const u8, not_usb: bool, number: u32 };

fn lessThan(_: void, a: Candidate, b: Candidate) bool {
    if (a.not_usb != b.not_usb) return !a.not_usb;
    if (a.number != b.number) return a.number < b.number;
    return std.mem.lessThan(u8, a.path, b.path);
}

/// All /dev/video* nodes, USB devices first (they are almost always real webcams), then by number.
pub fn videoDevices(a: std.mem.Allocator) std.mem.Allocator.Error![][:0]const u8 {
    var found: std.ArrayList(Candidate) = .empty;
    for (try listDir(a, "/dev")) |name| {
        if (!std.mem.startsWith(u8, name, "video") or name.len == 5 or !std.ascii.isDigit(name[5])) continue;
        var number: u32 = 0;
        for (name) |ch| {
            if (std.ascii.isDigit(ch)) number = number *% 10 +% (ch - '0');
        }
        var sysfs: [128]u8 = undefined;
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const link = std.mem.printSentinel(&sysfs, "/sys/class/video4linux/{s}/device", .{name}, 0) catch continue;
        const usb = if (sys.realpath(link, &real)) |r| std.mem.indexOf(u8, r, "/usb") != null else false;
        try found.append(a, .{ .path = try std.fmt.allocPrintSentinel(a, "/dev/{s}", .{name}, 0), .not_usb = !usb, .number = number });
    }
    std.mem.sort(Candidate, found.items, {}, lessThan);
    const out = try a.alloc([:0]const u8, found.items.len);
    for (found.items, out) |c, *o| o.* = c.path;
    return out;
}

/// The kernel's name for the device (e.g. "1080P Webcam"), or the node name if unknown.
pub fn deviceName(path: [:0]const u8, out: *[128]u8) []const u8 {
    var real: [std.fs.max_path_bytes]u8 = undefined; // also accepts /dev/v4l/by-id/... symlinks
    const node = std.fs.path.basename(sys.realpath(path, &real) orelse path);
    var sysfs: [192]u8 = undefined;
    const file = std.mem.printSentinel(&sysfs, "/sys/class/video4linux/{s}/name", .{node}, 0) catch return std.fs.path.basename(path);
    const text = sys.readSmallFile(file, out) orelse return std.fs.path.basename(path);
    return std.mem.trim(u8, text, " \t\r\n");
}

/// A /dev/v4l/by-id name for `path` if udev provides one (it survives renumbering).
pub fn stablePath(a: std.mem.Allocator, path: [:0]const u8) std.mem.Allocator.Error!?[:0]const u8 {
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const want = sys.realpath(path, &real) orelse return null;
    const links = try listDir(a, "/dev/v4l/by-id");
    std.mem.sort([:0]const u8, links, {}, struct {
        fn lt(_: void, x: [:0]const u8, y: [:0]const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (links) |name| {
        const link = try std.fmt.allocPrintSentinel(a, "/dev/v4l/by-id/{s}", .{name}, 0);
        var other: [std.fs.max_path_bytes]u8 = undefined;
        const r = sys.realpath(link, &other) orelse continue;
        if (std.mem.eql(u8, r, want)) return link;
    }
    return null;
}
