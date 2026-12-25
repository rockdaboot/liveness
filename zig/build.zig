const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // A watcher that runs all day: optimised by default (-Doptimize=debug|safe|fast|small).
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode (default: fast)") orelse .fast;

    // The cascade is turned into constant arrays by a tool that runs on the build machine.
    const gen = b.addExecutable(.{
        .name = "gencascade",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gencascade.zig"),
            .target = b.graph.host,
        }),
    });
    const run_gen = b.addRunArtifact(gen);
    run_gen.addFileArg(b.path("data/haarcascade_frontalface_default.xml"));
    const cascade_zig = run_gen.addOutputFileArg("cascade_data.zig");
    const cascade = b.createModule(.{ .root_source_file = cascade_zig });

    const detect = b.createModule(.{
        .root_source_file = b.path("src/detect.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "cascade_data", .module = cascade }},
    });

    const exe = b.addExecutable(.{
        .name = "liveness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // libc is used only for localtime_r and realpath.
            .link_libc = true,
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "detect", .module = detect }},
        }),
    });
    // A long-running program that parses camera data: position-independent, as distributions expect.
    exe.pie = true;
    b.installArtifact(exe);

    // Developer tool: run the detector on a PGM image, to compare it with OpenCV.
    const pgm = b.addExecutable(.{
        .name = "detect-pgm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/detect_pgm.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "detect", .module = detect }},
        }),
    });
    b.installArtifact(pgm);

    const run_step = b.step("run", "Run liveness (arguments after --)");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    for ([_]*std.Build.Module{ detect, exe.root_module }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
