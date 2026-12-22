//! Face detection: a port of the parts of OpenCV's `CascadeClassifier::detectMultiScale`
//! (stump-based Haar cascade, `scaleFactor`/`minNeighbors`/`minSize`) that this program uses.
//!
//! Differences from OpenCV, none of which change the yes/no answer `liveness` needs:
//!  * It answers "is there a face", not "where". `groupRectangles` is reduced to what decides
//!    that: candidate windows are clustered with OpenCV's similarity rule, and a face exists iff
//!    a cluster has more than `min_neighbors` members. (OpenCV's remaining step only drops
//!    clusters nested inside a strictly larger one; the largest cluster is never dropped.)
//!  * Integer arithmetic for the integral images, float for the feature sums (OpenCV: double).

const std = @import("std");
const cascade = @import("cascade_data");

pub const Params = struct {
    scale_factor: f64 = 1.1,
    min_neighbors: u32 = 5,
    /// Smallest face (window) edge in pixels of the analysed image.
    min_size: u32 = 30,
};

const win_w: u32 = cascade.window_width;
const win_h: u32 = cascade.window_height;
/// Variance normalisation uses the window minus a one-pixel border, as OpenCV does.
const norm_w: u32 = win_w - 2;
const norm_h: u32 = win_h - 2;
const norm_area: i64 = norm_w * norm_h;
/// OpenCV lowers every stage threshold by this much.
const stage_threshold_eps: f32 = 1e-5;
/// More raw candidates than this means the frame is noise; the rest are not collected.
const max_candidates = 4096;

/// A cascade stump with its feature already turned into integral-image offsets.
const Stump = struct {
    /// Per rectangle: offsets of the top-left, top-right, bottom-left, bottom-right corners
    /// relative to the window origin. Unused rectangles are all-zero with weight 0.
    corner: [3][4]u32,
    weight: [3]f32,
    threshold: f32,
    left: f32,
    right: f32,
};

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Detector = struct {
    /// The image to analyse (written by the caller), `width` x `height`, row-major.
    gray: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,

    scaled: []u8 = &.{},
    /// Integral images with one row and one column of zeros in front; row pitch is `stride`.
    sum: []i32 = &.{},
    sq: []u32 = &.{},
    stride: u32 = 0,
    stumps: []Stump = &.{},
    candidates: std.ArrayList(Rect) = .empty,
    parent: std.ArrayList(u32) = .empty,
    count: std.ArrayList(u32) = .empty,

    const gpa = std.heap.page_allocator;

    /// Prepare for images of this size; reallocates only when the size changes.
    pub fn setSize(self: *Detector, width: u32, height: u32) !void {
        if (self.width == width and self.height == height and self.gray.len != 0) return;
        self.free();
        errdefer self.free();
        const px = @as(usize, width) * height;
        self.stride = width + 1;
        const ipx = @as(usize, self.stride) * (height + 1);
        self.gray = try gpa.alloc(u8, px);
        self.scaled = try gpa.alloc(u8, px);
        self.sum = try gpa.alloc(i32, ipx);
        self.sq = try gpa.alloc(u32, ipx);
        self.width = width;
        self.height = height;
        self.stumps = try gpa.alloc(Stump, cascade.stumps.len);
        for (cascade.stumps, self.stumps) |s, *out| {
            const f = cascade.features[s.feature];
            out.* = .{ .corner = @splat(@splat(0)), .weight = @splat(0), .threshold = s.threshold, .left = s.left, .right = s.right };
            for (f.rects[0..f.n], 0..) |r, i| {
                out.corner[i] = rectCorners(self.stride, r.x, r.y, r.w, r.h);
                out.weight[i] = r.weight;
            }
        }
    }

    fn free(self: *Detector) void {
        if (self.gray.len != 0) gpa.free(self.gray);
        if (self.scaled.len != 0) gpa.free(self.scaled);
        if (self.sum.len != 0) gpa.free(self.sum);
        if (self.sq.len != 0) gpa.free(self.sq);
        if (self.stumps.len != 0) gpa.free(self.stumps);
        self.* = .{ .candidates = self.candidates, .parent = self.parent, .count = self.count };
    }

    /// Number of face clusters in `gray` (0 if none). Needs `setSize` and a filled `gray`.
    pub fn detect(self: *Detector, p: Params) !usize {
        self.candidates.clearRetainingCapacity();
        const w: i64 = self.width;
        const h: i64 = self.height;
        var factor: f64 = 1;
        while (true) : (factor *= p.scale_factor) {
            const win: i64 = cvRound(@as(f64, win_w) * factor);
            const sw: i64 = cvRound(@as(f64, @floatFromInt(w)) / factor);
            const sh: i64 = cvRound(@as(f64, @floatFromInt(h)) / factor);
            if (sw - win_w <= 0 or sh - win_h <= 0) break;
            if (win > w or win > h) break;
            if (win < p.min_size) continue;

            const img: []const u8 = if (sw == w and sh == h) self.gray else blk: {
                resizeLinear(self.gray, @intCast(w), @intCast(h), self.scaled, @intCast(sw), @intCast(sh));
                break :blk self.scaled;
            };
            integral(img, @intCast(sw), @intCast(sh), self.stride, self.sum, self.sq);

            const step: usize = if (factor > 2.0) 1 else 2;
            var y: usize = 0;
            while (y < sh - win_h) : (y += step) {
                var x: usize = 0;
                while (x < sw - win_w) : (x += step) {
                    if (!self.window(y * self.stride + x)) continue;
                    if (self.candidates.items.len >= max_candidates) break;
                    try self.candidates.append(gpa, .{
                        .x = cvRound(@as(f64, @floatFromInt(x)) * factor),
                        .y = cvRound(@as(f64, @floatFromInt(y)) * factor),
                        .w = @intCast(win),
                        .h = @intCast(win),
                    });
                }
            }
        }
        return self.clusters(p.min_neighbors);
    }

    /// Does the cascade accept the window whose top-left integral-image offset is `base`?
    fn window(self: *const Detector, base: usize) bool {
        const sum = self.sum;
        const sq = self.sq;
        const n = rectCorners(self.stride, 1, 1, norm_w, norm_h);
        const s: i64 = sum[base + n[3]] - sum[base + n[1]] - sum[base + n[2]] + sum[base + n[0]];
        const q: i64 = @as(i32, @bitCast(sq[base + n[3]] -% sq[base + n[1]] -% sq[base + n[2]] +% sq[base + n[0]]));
        const nf_sq: f64 = @floatFromInt(norm_area * q - s * s);
        if (!(nf_sq > 0)) return false; // flat window
        const inv: f32 = @floatCast(1.0 / @sqrt(nf_sq));
        // OpenCV also skips low-contrast windows: it requires a pixel standard deviation > 10
        // (area * inv == 1 / sigma).
        if (!(@as(f64, @floatFromInt(norm_area)) * inv < 0.1)) return false;

        var k: usize = 0;
        for (cascade.stages) |stage| {
            var acc: f64 = 0;
            for (self.stumps[k .. k + stage.count]) |st| {
                var v: f32 = 0;
                inline for (0..2) |i| {
                    const c = st.corner[i];
                    const d: i32 = sum[base + c[3]] - sum[base + c[1]] - sum[base + c[2]] + sum[base + c[0]];
                    v += st.weight[i] * @as(f32, @floatFromInt(d));
                }
                if (st.weight[2] != 0) { // three-rectangle features only
                    const c = st.corner[2];
                    const d: i32 = sum[base + c[3]] - sum[base + c[1]] - sum[base + c[2]] + sum[base + c[0]];
                    v += st.weight[2] * @as(f32, @floatFromInt(d));
                }
                acc += if (v * inv < st.threshold) st.left else st.right;
            }
            if (acc < stage.threshold - stage_threshold_eps) return false;
            k += stage.count;
        }
        return true;
    }

    /// Cluster the candidates as OpenCV's `partition(.., SimilarRects(0.2))` does and return how
    /// many clusters have more than `min_neighbors` members.
    fn clusters(self: *Detector, min_neighbors: u32) !usize {
        const rects = self.candidates.items;
        try self.parent.resize(gpa, rects.len);
        try self.count.resize(gpa, rects.len);
        const parent = self.parent.items;
        for (parent, 0..) |*p, i| p.* = @intCast(i);
        for (0..rects.len) |i| {
            for (i + 1..rects.len) |j| {
                if (similar(rects[i], rects[j])) {
                    const a = find(parent, @intCast(i));
                    const b = find(parent, @intCast(j));
                    if (a != b) parent[b] = a;
                }
            }
        }
        const count = self.count.items;
        @memset(count, 0);
        for (0..rects.len) |i| count[find(parent, @intCast(i))] += 1;
        var found: usize = 0;
        for (count) |c| {
            if (c > min_neighbors) found += 1;
        }
        return found;
    }
};

fn find(parent: []u32, i: u32) u32 {
    var r = i;
    while (parent[r] != r) r = parent[r];
    var c = i;
    while (parent[c] != r) {
        const next = parent[c];
        parent[c] = r;
        c = next;
    }
    return r;
}

/// OpenCV's `SimilarRects` with eps = 0.2 (`GROUP_EPS`).
fn similar(a: Rect, b: Rect) bool {
    const delta = 0.2 * @as(f64, @floatFromInt(@min(a.w, b.w) + @min(a.h, b.h))) * 0.5;
    const d = struct {
        fn f(x: i32, y: i32) f64 {
            return @floatFromInt(@abs(x - y));
        }
    }.f;
    return d(a.x, b.x) <= delta and d(a.y, b.y) <= delta and
        d(a.x + a.w, b.x + b.w) <= delta and d(a.y + a.h, b.y + b.h) <= delta;
}

fn rectCorners(stride: u32, x: u32, y: u32, w: u32, h: u32) [4]u32 {
    const tl = y * stride + x;
    return .{ tl, tl + w, tl + h * stride, tl + h * stride + w };
}

/// Round half to even, like OpenCV's `cvRound`.
fn cvRound(v: f64) i32 {
    const r = @round(v);
    if (@abs(v - @trunc(v)) == 0.5 and @mod(r, 2.0) != 0) return @intFromFloat(r - std.math.sign(v));
    return @intFromFloat(r);
}

/// Summed-area tables of the pixels and of their squares. Row 0 and column 0 are zero.
fn integral(img: []const u8, w: u32, h: u32, stride: u32, sum: []i32, sq: []u32) void {
    @memset(sum[0..stride], 0);
    @memset(sq[0..stride], 0);
    for (0..h) |y| {
        const row = img[y * w ..][0..w];
        const o = (y + 1) * stride;
        sum[o] = 0;
        sq[o] = 0;
        var rs: i32 = 0;
        var rq: u32 = 0;
        for (row, 0..) |px, x| {
            rs += px;
            rq +%= @as(u32, px) * px;
            sum[o + x + 1] = sum[o - stride + x + 1] + rs;
            sq[o + x + 1] = sq[o - stride + x + 1] +% rq;
        }
    }
}

/// Bilinear downscale in OpenCV's `INTER_LINEAR` fixed-point arithmetic (11-bit weights).
pub fn resizeLinear(src: []const u8, sw: u32, sh: u32, dst: []u8, dw: u32, dh: u32) void {
    const scale_x = @as(f64, @floatFromInt(sw)) / @as(f64, @floatFromInt(dw));
    const scale_y = @as(f64, @floatFromInt(sh)) / @as(f64, @floatFromInt(dh));
    for (0..dh) |dy| {
        const ty = tap(dy, scale_y, sh);
        const r0 = src[ty.lo * sw ..][0..sw];
        const r1 = src[ty.hi * sw ..][0..sw];
        for (0..dw) |dx| {
            const tx = tap(dx, scale_x, sw);
            const a: i32 = @as(i32, r0[tx.lo]) * tx.w0 + @as(i32, r0[tx.hi]) * tx.w1;
            const b: i32 = @as(i32, r1[tx.lo]) * tx.w0 + @as(i32, r1[tx.hi]) * tx.w1;
            dst[dy * dw + dx] = @intCast((a * ty.w0 + b * ty.w1 + (1 << 21)) >> 22);
        }
    }
}

const Tap = struct { lo: usize, hi: usize, w0: i32, w1: i32 };

fn tap(d: usize, scale: f64, n: u32) Tap {
    var f = (@as(f64, @floatFromInt(d)) + 0.5) * scale - 0.5;
    var s: i64 = @intFromFloat(@floor(f));
    f -= @floatFromInt(s);
    if (s < 0) {
        f = 0;
        s = 0;
    } else if (s >= n - 1) {
        f = 0;
        s = n - 1;
    }
    const w1: i32 = cvRound(f * 2048);
    const lo: usize = @intCast(s);
    return .{ .lo = lo, .hi = @min(lo + 1, n - 1), .w0 = 2048 - w1, .w1 = w1 };
}

/// Area-average downscale of one channel of a strided image (`INTER_AREA`): pixel (x, y) is
/// `src[y * stride + x * step]`. `step` 2 reads the luma of YUYV.
pub fn resizeArea(src: []const u8, sw: u32, sh: u32, stride: u32, step: u32, dst: []u8, dw: u32, dh: u32) void {
    const px = struct {
        fn at(s: []const u8, st: u32, sp: u32, x: usize, y: usize) u32 {
            return s[y * st + x * sp];
        }
    }.at;
    if (sw % dw == 0 and sh % dh == 0) {
        const fx = sw / dw;
        const fy = sh / dh;
        const area = fx * fy;
        for (0..dh) |dy| {
            for (0..dw) |dx| {
                var t: u32 = 0;
                for (0..fy) |j| for (0..fx) |i| {
                    t += px(src, stride, step, dx * fx + i, dy * fy + j);
                };
                dst[dy * dw + dx] = @intCast((t + area / 2) / area);
            }
        }
        return;
    }
    const scale_x = @as(f64, @floatFromInt(sw)) / @as(f64, @floatFromInt(dw));
    const scale_y = @as(f64, @floatFromInt(sh)) / @as(f64, @floatFromInt(dh));
    for (0..dh) |dy| {
        const y0 = @as(f64, @floatFromInt(dy)) * scale_y;
        const y1 = @min(y0 + scale_y, @as(f64, @floatFromInt(sh)));
        for (0..dw) |dx| {
            const x0 = @as(f64, @floatFromInt(dx)) * scale_x;
            const x1 = @min(x0 + scale_x, @as(f64, @floatFromInt(sw)));
            var acc: f64 = 0;
            var wsum: f64 = 0;
            var r: usize = @intFromFloat(@floor(y0));
            while (@as(f64, @floatFromInt(r)) < y1) : (r += 1) {
                const wy = @min(@as(f64, @floatFromInt(r + 1)), y1) - @max(@as(f64, @floatFromInt(r)), y0);
                var c: usize = @intFromFloat(@floor(x0));
                while (@as(f64, @floatFromInt(c)) < x1) : (c += 1) {
                    const wx = @min(@as(f64, @floatFromInt(c + 1)), x1) - @max(@as(f64, @floatFromInt(c)), x0);
                    acc += wy * wx * @as(f64, @floatFromInt(px(src, stride, step, c, r)));
                    wsum += wy * wx;
                }
            }
            dst[dy * dw + dx] = @intFromFloat(@floor(acc / wsum + 0.5));
        }
    }
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "cascade constants are consistent" {
    var n: usize = 0;
    for (cascade.stages) |s| n += s.count;
    try testing.expectEqual(cascade.stumps.len, n);
    try testing.expectEqual(25, cascade.stages.len);
    try testing.expectEqual(24, cascade.window_width);
    try testing.expect(cascade.stumps.len == cascade.features.len);
}

test "integral image matches brute force" {
    var img: [7 * 5]u8 = undefined;
    for (&img, 0..) |*p, i| p.* = @intCast((i * 37 + 11) % 256);
    var sum: [8 * 6]i32 = undefined;
    var sq: [8 * 6]u32 = undefined;
    integral(&img, 7, 5, 8, &sum, &sq);
    for (0..6) |y| for (0..8) |x| {
        var s: i32 = 0;
        var q: u32 = 0;
        for (0..y) |j| for (0..x) |i| {
            s += img[j * 7 + i];
            q += @as(u32, img[j * 7 + i]) * img[j * 7 + i];
        };
        try testing.expectEqual(s, sum[y * 8 + x]);
        try testing.expectEqual(q, sq[y * 8 + x]);
    };
}

test "area resize averages 2x2 blocks of the luma channel" {
    // 4x2 YUYV-like source (step 2): luma bytes are at even offsets.
    const src = [_]u8{ 10, 99, 20, 99, 30, 99, 40, 99, 50, 99, 60, 99, 70, 99, 80, 99 };
    var dst: [2]u8 = undefined;
    resizeArea(&src, 4, 2, 8, 2, &dst, 2, 1);
    try testing.expectEqual(@as(u8, 35), dst[0]); // (10+20+50+60)/4 = 35
    try testing.expectEqual(@as(u8, 55), dst[1]); // (30+40+70+80)/4 = 55
}

test "area resize with a non-integer ratio keeps a flat image flat" {
    var src: [5 * 5]u8 = @splat(77);
    var dst: [2 * 2]u8 = undefined;
    resizeArea(&src, 5, 5, 5, 1, &dst, 2, 2);
    for (dst) |p| try testing.expectEqual(@as(u8, 77), p);
}

test "linear resize keeps a flat image flat and is the identity at scale 1" {
    var src: [9 * 9]u8 = @splat(200);
    var dst: [4 * 4]u8 = undefined;
    resizeLinear(&src, 9, 9, &dst, 4, 4);
    for (dst) |p| try testing.expectEqual(@as(u8, 200), p);
    var ramp: [8]u8 = .{ 0, 10, 20, 30, 40, 50, 60, 70 };
    var same: [8]u8 = undefined;
    resizeLinear(&ramp, 8, 1, &same, 8, 1);
    try testing.expectEqualSlices(u8, &ramp, &same);
}

test "cvRound rounds half to even" {
    try testing.expectEqual(@as(i32, 2), cvRound(2.5));
    try testing.expectEqual(@as(i32, 4), cvRound(3.5));
    try testing.expectEqual(@as(i32, 3), cvRound(2.6));
    try testing.expectEqual(@as(i32, 0), cvRound(0.4));
}

test "clusters: more than min_neighbors similar windows make a face, scattered ones do not" {
    var d: Detector = .{};
    defer d.candidates.deinit(Detector.gpa);
    defer d.parent.deinit(Detector.gpa);
    defer d.count.deinit(Detector.gpa);

    // Six near-identical windows: a cluster of 6 > 5.
    for (0..6) |i| try d.candidates.append(Detector.gpa, .{ .x = 100 + @as(i32, @intCast(i)), .y = 50, .w = 40, .h = 40 });
    try testing.expectEqual(@as(usize, 1), try d.clusters(5));
    // Five are not enough.
    d.candidates.shrinkRetainingCapacity(5);
    try testing.expectEqual(@as(usize, 0), try d.clusters(5));
    // Many windows, all far apart: no cluster.
    d.candidates.clearRetainingCapacity();
    for (0..20) |i| try d.candidates.append(Detector.gpa, .{ .x = @as(i32, @intCast(i)) * 100, .y = 0, .w = 30, .h = 30 });
    try testing.expectEqual(@as(usize, 0), try d.clusters(5));
}

test "a flat or noisy image contains no face" {
    var d: Detector = .{};
    try d.setSize(320, 240);
    @memset(d.gray, 128);
    try testing.expectEqual(@as(usize, 0), try d.detect(.{}));
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().bytes(d.gray);
    try testing.expectEqual(@as(usize, 0), try d.detect(.{}));
}
