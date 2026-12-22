//! Developer tool: print the number of face clusters found in a binary PGM (P5) image.
//! Used to compare this detector with OpenCV's on the same pictures.
//!
//! Usage: detect-pgm [--rects] [--scale F] [--neighbors N] [--min-size N] file.pgm...
//! With --repeat N, detection runs N times and the mean CPU time per run is printed.
//! With --rects, every raw candidate window (x y w h) is printed as well.

const std = @import("std");
const detect = @import("detect");

fn cpuSeconds() f64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.PROCESS_CPUTIME_ID, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var params: detect.Params = .{};
    var rects = false;
    var repeat: u32 = 1;
    var det: detect.Detector = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--rects")) {
            rects = true;
        } else if (std.mem.eql(u8, a, "--repeat")) {
            i += 1;
            repeat = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--scale")) {
            i += 1;
            params.scale_factor = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, a, "--neighbors")) {
            i += 1;
            params.min_neighbors = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--min-size")) {
            i += 1;
            params.min_size = try std.fmt.parseInt(u32, args[i], 10);
        } else {
            const data = try std.Io.Dir.cwd().readFileAlloc(io, a, gpa, .limited(64 << 20));
            defer gpa.free(data);
            var it = std.mem.tokenizeAny(u8, data, " \t\r\n");
            if (!std.mem.eql(u8, it.next() orelse "", "P5")) return error.NotP5;
            const w = try std.fmt.parseInt(u32, it.next().?, 10);
            const h = try std.fmt.parseInt(u32, it.next().?, 10);
            _ = it.next(); // maxval
            const pixels = data[data.len - @as(usize, w) * h ..];
            try det.setSize(w, h);
            @memcpy(det.gray, pixels);
            var buf: [256]u8 = undefined;
            var faces = try det.detect(params);
            if (repeat > 1) {
                const t0 = cpuSeconds();
                for (0..repeat) |_| faces = try det.detect(params);
                const per = (cpuSeconds() - t0) / @as(f64, @floatFromInt(repeat));
                const tl = try std.fmt.bufPrint(&buf, "{s} cpu_ms_per_detect={d:.3}\n", .{ a, per * 1000 });
                try std.Io.File.stdout().writeStreamingAll(io, tl);
            }
            if (rects) for (det.candidates.items) |r| {
                const rl = try std.fmt.bufPrint(&buf, "{d} {d} {d} {d}\n", .{ r.x, r.y, r.w, r.h });
                try std.Io.File.stdout().writeStreamingAll(io, rl);
            };
            const line = try std.fmt.bufPrint(&buf, "{s} clusters={d} raw={d}\n", .{ a, faces, det.candidates.items.len });
            try std.Io.File.stdout().writeStreamingAll(io, line);
        }
    }
}
