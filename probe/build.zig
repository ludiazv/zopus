const std = @import("std");

/// Import the `Translator` helper from the `translate_c` dependency.
/// This build script only compiles once the dependency has been fetched
/// (`zig fetch --save <url#tag>`), which is step 1 of the per-candidate
/// probe procedure (spec 1A).
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});

    const translate_c = b.dependency("translate_c", .{});

    // ------------------------------------------------------------------
    // C1: minimal header (typedef'd struct, enum, int32 constant, function,
    // function-like macro). Compile-only.
    // ------------------------------------------------------------------
    const small: Translator = .init(translate_c, .{
        .name = "small",
        .c_source_file = b.path("small.h"),
        .target = target,
        .optimize = .ReleaseFast,
        .warnings = .show,
    });
    const small_test_mod = b.createModule(.{
        .root_source_file = b.path("test_small.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    small_test_mod.addImport("small", small.mod);
    const c1 = b.addTest(.{ .name = "c1_small", .root_module = small_test_mod });

    // ------------------------------------------------------------------
    // C2: real header (vendored opus.h with its include path). Compile-only.
    // ------------------------------------------------------------------
    const opus: Translator = .init(translate_c, .{
        .name = "opus_c",
        .c_source_file = b.path("../third_party/opus/include/opus.h"),
        .target = target,
        .optimize = .ReleaseFast,
        .warnings = .show,
    });
    opus.addIncludePath(b.path("../third_party/opus/include"));
    const opus_test_mod = b.createModule(.{
        .root_source_file = b.path("test_opus.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    opus_test_mod.addImport("opus_c", opus.mod);
    const c2 = b.addTest(.{ .name = "c2_opus", .root_module = opus_test_mod });

    // ------------------------------------------------------------------
    // C4: determinism. Translate the real header twice; the outputs must be
    // byte-identical.
    // ------------------------------------------------------------------
    const opus_a: Translator = .init(translate_c, .{
        .name = "opus_c_a",
        .c_source_file = b.path("../third_party/opus/include/opus.h"),
        .target = target,
        .optimize = .ReleaseFast,
        .warnings = .show,
    });
    opus_a.addIncludePath(b.path("../third_party/opus/include"));
    const opus_b: Translator = .init(translate_c, .{
        .name = "opus_c_b",
        .c_source_file = b.path("../third_party/opus/include/opus.h"),
        .target = target,
        .optimize = .ReleaseFast,
        .warnings = .show,
    });
    opus_b.addIncludePath(b.path("../third_party/opus/include"));
    const c4 = b.addSystemCommand(&.{ "cmp" });
    c4.addFileArg(opus_a.output_file);
    c4.addFileArg(opus_b.output_file);

    const probe_step = b.step("probe", "Run translate-c probe checks C1-C5 (compile only)");
    probe_step.dependOn(&c1.step);
    probe_step.dependOn(&c2.step);
    probe_step.dependOn(&c4.step);
    b.default_step = probe_step;
}