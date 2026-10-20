const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "wavopus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The whole integration surface: one dependency, one named module.
    // The root build.zig exposes its package root (src/root.zig) as the
    // public module "zopus"; consumers import it as a single package.
    const zopus = b.dependency("zopus", .{});
    const zopus_mod = zopus.module("zopus");
    exe.root_module.addImport("zopus", zopus_mod);

    b.installArtifact(exe);

    // `zig build run -- <args>` forwards everything after `--` to the exe.
    const run = std.Build.Step.Run.create(b, "run wavopus");
    run.addArtifactArg(exe);
    std.Build.Step.Run.addPassthruArgs(run);
    const run_step = b.step("run", "build and run wavopus with the given arguments");
    run_step.dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "wavopus_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addImport("zopus", zopus_mod);
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "run wavopus unit tests");
    test_step.dependOn(&run_tests.step);
}
