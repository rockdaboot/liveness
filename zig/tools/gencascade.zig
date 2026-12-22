//! Build-time tool: converts OpenCV's stump-based Haar cascade XML into a Zig source file of
//! constant arrays, so the program needs no XML parser (and no cascade file) at run time.
//!
//! Usage: gencascade <cascade.xml> <output.zig>

const std = @import("std");

const Rect = struct { x: u8, y: u8, w: u8, h: u8, weight: f32 };
const Feature = struct { n: usize = 0, rects: [3]Rect = undefined };
const Stump = struct { feature: u16, threshold: f32, left: f32 = 0, right: f32 = 0 };
const Stage = struct { count: u16, threshold: f32 };

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("gencascade: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    // Everything lives until exit, so use the process arena and leave freeing to the OS.
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) fail("usage: gencascade <cascade.xml> <output.zig>", .{});

    const xml = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(16 << 20));

    var stages: std.ArrayList(Stage) = .empty;
    var stumps: std.ArrayList(Stump) = .empty;
    var features: std.ArrayList(Feature) = .empty;
    var win_w: ?u32 = null;
    var win_h: ?u32 = null;
    var in_features = false;
    var stage_start: usize = 0;
    var stage_threshold: ?f32 = null;

    // A minimal tag scanner: the cascade file is machine-written and regular.
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, pos, '<')) |lt| {
        const gt = std.mem.indexOfScalarPos(u8, xml, lt, '>') orelse fail("unterminated tag", .{});
        const tag = xml[lt + 1 .. gt];
        const next_lt = std.mem.indexOfScalarPos(u8, xml, gt, '<') orelse xml.len;
        const text = std.mem.trim(u8, xml[gt + 1 .. next_lt], " \t\r\n");
        pos = gt + 1;

        if (tag.len > 0 and (tag[0] == '?' or tag[0] == '!')) continue;
        if (std.mem.eql(u8, tag, "featureType") and !std.mem.eql(u8, text, "HAAR")) fail("only HAAR features are supported", .{});
        if (std.mem.eql(u8, tag, "stageType") and !std.mem.eql(u8, text, "BOOST")) fail("only BOOST stages are supported", .{});
        if (std.mem.eql(u8, tag, "width") and win_w == null) win_w = try std.fmt.parseInt(u32, text, 10);
        if (std.mem.eql(u8, tag, "height") and win_h == null) win_h = try std.fmt.parseInt(u32, text, 10);
        if (std.mem.eql(u8, tag, "tilted") and !std.mem.eql(u8, text, "0")) fail("tilted features are not supported", .{});

        if (std.mem.eql(u8, tag, "stageThreshold")) {
            stage_start = stumps.items.len;
            stage_threshold = try std.fmt.parseFloat(f32, text);
        } else if (std.mem.eql(u8, tag, "internalNodes")) {
            var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
            const left = try std.fmt.parseInt(i32, it.next().?, 10);
            const right = try std.fmt.parseInt(i32, it.next().?, 10);
            if (left != 0 or right != -1) fail("only stump classifiers (one node, two leaves) are supported", .{});
            const feature = try std.fmt.parseInt(u16, it.next().?, 10);
            const threshold = try std.fmt.parseFloat(f32, it.next().?);
            if (it.next() != null) fail("weak classifier is not a stump", .{});
            try stumps.append(gpa, .{ .feature = feature, .threshold = threshold });
        } else if (std.mem.eql(u8, tag, "leafValues")) {
            var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
            stumps.items[stumps.items.len - 1].left = try std.fmt.parseFloat(f32, it.next().?);
            stumps.items[stumps.items.len - 1].right = try std.fmt.parseFloat(f32, it.next().?);
            if (it.next() != null) fail("weak classifier is not a stump", .{});
        } else if (std.mem.eql(u8, tag, "/weakClassifiers")) {
            try stages.append(gpa, .{
                .count = @intCast(stumps.items.len - stage_start),
                .threshold = stage_threshold orelse fail("stage without threshold", .{}),
            });
            stage_threshold = null;
        } else if (std.mem.eql(u8, tag, "features")) {
            in_features = true;
        } else if (in_features and std.mem.eql(u8, tag, "rects")) {
            try features.append(gpa, .{});
        } else if (in_features and std.mem.eql(u8, tag, "_") and text.len > 0) {
            // "x y w h weight." (the trailing dot belongs to the XML writer, not the number)
            var it = std.mem.tokenizeAny(u8, std.mem.trimEnd(u8, text, "."), " \t\r\n");
            const f = &features.items[features.items.len - 1];
            if (f.n == f.rects.len) fail("more than {d} rectangles in a feature", .{f.rects.len});
            f.rects[f.n] = .{
                .x = try std.fmt.parseInt(u8, it.next().?, 10),
                .y = try std.fmt.parseInt(u8, it.next().?, 10),
                .w = try std.fmt.parseInt(u8, it.next().?, 10),
                .h = try std.fmt.parseInt(u8, it.next().?, 10),
                .weight = try std.fmt.parseFloat(f32, it.next().?),
            };
            f.n += 1;
        }
    }

    for (stumps.items) |s| if (s.feature >= features.items.len) fail("stump refers to missing feature {d}", .{s.feature});
    if (stages.items.len == 0 or win_w == null or win_h == null) fail("incomplete cascade", .{});

    var out: std.Io.Writer.Allocating = .init(gpa);
    const w = &out.writer;
    try w.print(
        \\// Generated by tools/gencascade.zig from {s}; do not edit.
        \\pub const Rect = struct {{ x: u8, y: u8, w: u8, h: u8, weight: f32 }};
        \\pub const Feature = struct {{ n: u8, rects: [3]Rect }};
        \\pub const Stump = struct {{ feature: u16, threshold: f32, left: f32, right: f32 }};
        \\pub const Stage = struct {{ count: u16, threshold: f32 }};
        \\pub const window_width = {d};
        \\pub const window_height = {d};
        \\
    , .{ std.fs.path.basename(args[1]), win_w.?, win_h.? });

    try w.writeAll("pub const stages = [_]Stage{\n");
    for (stages.items) |s| try w.print("    .{{ .count = {d}, .threshold = {d} }},\n", .{ s.count, s.threshold });
    try w.writeAll("};\npub const stumps = [_]Stump{\n");
    for (stumps.items) |s| try w.print(
        "    .{{ .feature = {d}, .threshold = {d}, .left = {d}, .right = {d} }},\n",
        .{ s.feature, s.threshold, s.left, s.right },
    );
    try w.writeAll("};\npub const features = [_]Feature{\n");
    for (features.items) |f| {
        try w.print("    .{{ .n = {d}, .rects = .{{", .{f.n});
        for (0..3) |i| {
            const r: Rect = if (i < f.n) f.rects[i] else .{ .x = 0, .y = 0, .w = 0, .h = 0, .weight = 0 };
            try w.print(" .{{ .x = {d}, .y = {d}, .w = {d}, .h = {d}, .weight = {d} }},", .{ r.x, r.y, r.w, r.h, r.weight });
        }
        try w.writeAll(" } },\n");
    }
    try w.writeAll("};\n");

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = out.written() });
}
