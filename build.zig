//! zopus: static libopus 1.6.1 (float, encode/decode) built with Zig 0.17.
//!
//! See doc/plan.md (spec v1.2) for the full requirements.
//!
//! - `zig build`                build + install libopus.a, headers, C example,
//!                              and run the Zig tests and the external
//!                              consumer check (host x86_64 only).
//! - `zig build test`           run the Zig tests for the current
//!                              configuration.
//! - `zig build cross-check`    build every x86_64 SIMD level plus the
//!                              -Dsimd=off reference build, run their tests,
//!                              and execute the T3/T7/T8 cross-build checks.
//! - `-Dtarget`, `-Dcpu`, `-Doptimize` standard options. Default CPU is the
//!   architecture baseline (B6).
//! - `-Dsimd=on|off`            SIMD groups for the target architecture.
//!                              `-Dsimd=off` is the reference build (B10).
//! - `-Dubsan`                  build-only mode: produce a UBSan-instrumented,
//!                              non-installed archive (libopus_ubsan.a) for CI.
//!                              The installed artifact is always built with
//!                              sanitize_c = .off.

const std = @import("std");
const sources = @import("build/sources.zig");
const Translator = @import("translate_c").Translator;

/// S3: the vendored tree root, relative to the build root. Paths in
/// build/sources.zig are relative to this directory.
const tree_root = "third_party/opus";

/// X3: base flags for every C source file (upstream builds with
/// -fno-strict-aliasing; all other configuration comes from config.h).
/// -DHAVE_CONFIG_H makes the sources include the generated config.h
/// (upstream CMake instead passes every value as a compile definition;
/// the spec requires a generated config.h, so we define only the
/// include guard here and everything else in the header itself).
const base_c_flags = [_][]const u8{
    "-fno-strict-aliasing",
    "-DHAVE_CONFIG_H",
};

pub fn build(b: *std.Build) !void {
    const optimize = b.standardOptimizeOption(.{});
    // B6: 0.17's standardTargetOptions resolves the default CPU to the
    // *native* CPU when the architecture is native; the spec requires the
    // default CPU to be the architecture baseline, so force it here.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const simd_option = b.option(SimdOption, "simd", "SIMD optimization groups for the target architecture (x86 SSE/AVX, aarch64 NEON). off = reference build.") orelse .on;
    const simd_enabled = simd_option == .on;

    // D1: translate_c is pinned in build.zig.zon (zig fetch --save).
    const translate_c = b.dependency("translate_c", .{});

    // S3: every .c/.s file in the vendored tree must be accounted for.
    // M1.4: the version string is derived from the vendored tree
    // (third_party/opus/package_version), never hardcoded.
    const version = try checkSourceAccounting(b);

    // -Dubsan: build-only mode. Produce a UBSan-instrumented, non-installed
    // archive for CI (upstream's changelog is full of UBSan-found fixes; this
    // keeps an instrumented build reproducible without putting __ubsan_*
    // references into the shipped artifact). Nothing is installed, no tests
    // run, no consumer links (the upstream C code carries UBSan-instrumented
    // sites - measured: 922 __ubsan_* references in the 1.6.1 instrumented
    // archive - so an instrumented consumer is expected to report findings;
    // that is the point of the CI-only mode).
    const ubsan = b.option(
        bool,
        "ubsan",
        "Build a UBSan-instrumented, non-installed archive (libopus_ubsan.a) for CI.",
    ) orelse false;
    if (ubsan) {
        const ubsan_lib = buildLibopus(b, .{
            .name = "opus_ubsan",
            .target = target,
            .simd_enabled = simd_enabled,
            .optimize = optimize,
            .ubsan = true,
            .version = version,
        });
        // The Compile step only emits the archive when something requests
        // it; `ar t` materializes it in the cache and lists its contents as
        // evidence. Nothing is installed.
        const verify = std.Build.Step.Run.create(b, "verify ubsan archive");
        verify.addArg("ar");
        verify.addArg("t");
        verify.addFileArg(ubsan_lib.getEmittedBin());
        b.default_step.dependOn(&verify.step);
        return;
    }

    // ------------------------------------------------------------------
    // Main artifacts for the requested target.
    // ------------------------------------------------------------------
    const lib = buildLibopus(b, .{
        .name = "opus",
        .target = target,
        .simd_enabled = simd_enabled,
        .optimize = optimize,
        .ubsan = false,
        .version = version,
    });

    // B8: raw Zig module generated from the vendored public header.
    const opus_c = translateOpusHeader(b, translate_c, target, optimize);

    // Wrapper module (src/opus.zig) and package root (src/root.zig).
    const opus_mod = b.addModule("opus", .{
        .root_source_file = b.path("src/opus.zig"),
        .target = target,
        .optimize = optimize,
    });
    opus_mod.addImport("opus_c", opus_c);
    opus_mod.link_libc = true;

    const root_mod = b.addModule("zopus", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_mod.addImport("opus", opus_mod);
    // Consumers of the public module get the static libopus linked
    // automatically (the module itself only references the symbols).
    root_mod.linkLibrary(lib);

    // Ogg: vendored libogg 1.3.6 framing layer (buildLibOgg), its raw
    // binding (ogg_c) and the public ogg module (src/ogg.zig).
    const ogg_lib = buildLibOgg(b, target, optimize);
    const ogg_c = translateOggHeader(b, translate_c, target, optimize);
    const ogg_mod = b.addModule("ogg", .{
        .root_source_file = b.path("src/ogg.zig"),
        .target = target,
        .optimize = optimize,
    });
    ogg_mod.addImport("opus", opus_mod);
    ogg_mod.addImport("ogg_c", ogg_c);
    ogg_mod.link_libc = true;
    root_mod.addImport("ogg", ogg_mod);
    root_mod.linkLibrary(ogg_lib);

    // B5: library under lib/, public headers under include/opus/.
    b.installArtifact(lib);
    lib.installHeadersDirectory(b.path("third_party/opus/include"), "opus", .{});

    // T3: C example, compiled by zig cc (the build system's C compiler) and
    // linked against the static library.
    const c_example = buildCExample(b, lib, lib.getEmittedIncludeTree(), target, optimize);
    b.installArtifact(c_example);

    const is_host = target.result.cpu.arch == b.graph.host.result.cpu.arch and
        target.result.os.tag == b.graph.host.result.os.tag and
        target.result.abi == b.graph.host.result.abi;

    // Tests for the current configuration (T1 unit, T2, T4, T6).
    const test_step = b.step("test", "Run the Zig tests for the current configuration (host targets only).");

    // examples: build + test the bundled example from the root, so the
    // README's reference usage cannot rot silently. Runs the example's
    // own build in its own directory (relative to this build root).
    // Runs the example's own build in its own directory, with this
    // build's own zig (b.graph.zig_exe) rather than a PATH lookup, so
    // it works even with a stripped PATH.
    {
        const ex_dir: std.Build.LazyPath = .{ .src_path = .{ .owner = b, .sub_path = "examples/wavopus" } };
        const ex_build = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        ex_build.cwd = ex_dir;
        const ex_test = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test" });
        ex_test.cwd = ex_dir;
        const examples_step = b.step("examples", "build and test examples/wavopus");
        examples_step.dependOn(&ex_build.step);
        examples_step.dependOn(&ex_test.step);
    }
    if (is_host) {
        const sources_mod = b.createModule(.{
            .root_source_file = b.path("build/sources.zig"),
            .target = target,
            .optimize = optimize,
        });
        const test_mod = b.createModule(.{
            .root_source_file = b.path("tests/test.zig"),
            .target = target,
            .optimize = optimize,
        });
        test_mod.addImport("opus", opus_mod);
        test_mod.addImport("opus_c", opus_c);
        test_mod.addImport("sources", sources_mod);
        // T9 golden hashes apply only to the default host configuration
        // (baseline x86_64, SIMD on, Debug): the kernels of other
        // configurations legitimately produce different bytes.
        const test_config_options = b.addOptions();
        std.Build.Step.Options.addOption(test_config_options, bool, "check_golden_hashes", simd_enabled and
            target.result.cpu.model == std.Target.Cpu.Model.baseline(.x86_64, target.result.os) and
            optimize == .debug);
        test_mod.addOptions("test_config", test_config_options);
        test_mod.linkLibrary(lib);
        const tests = b.addTest(.{ .name = "test", .root_module = test_mod });
        const run_tests = b.addRunArtifact(tests);
        b.default_step.dependOn(&run_tests.step);
        test_step.dependOn(&run_tests.step);

        // Ogg (Stage 2) tests: writer, PacketReader and Reader.
        const ogg_test_mod = b.createModule(.{
            .root_source_file = b.path("tests/ogg_test.zig"),
            .target = target,
            .optimize = optimize,
        });
        ogg_test_mod.addImport("opus", opus_mod);
        ogg_test_mod.addImport("ogg", ogg_mod);
        ogg_test_mod.addImport("ogg_c", ogg_c);
        ogg_test_mod.linkLibrary(lib);
        ogg_test_mod.linkLibrary(ogg_lib);
        const ogg_tests = b.addTest(.{ .name = "ogg_test", .root_module = ogg_test_mod });
        const run_ogg_tests = b.addRunArtifact(ogg_tests);
        b.default_step.dependOn(&run_ogg_tests.step);
        test_step.dependOn(&run_ogg_tests.step);
    }

    // B2 regression: the archive must be linkable by an external C
    // consumer compiled outside the build graph (zig cc). The in-graph C
    // example is not a sufficient check: the build system links its own
    // sanitizer runtime for its own artifacts, so a Debug archive carrying
    // __ubsan_* references would still link in-graph while failing for a
    // real consumer. The check consumes the same generated files that the
    // install step copies (the library archive and the emitted include
    // tree, which is exactly the installed include/opus/ layout).
    if (is_host) {
        addExternalConsumerCheck(b, lib);
    }

    // aarch64 (T1/T3 compile-and-link evidence, automated): the wrapper
    // must type-check against the aarch64-translated header, and the
    // installed artifacts must be verified (AArch64 machine type, NEON
    // objects, required/forbidden symbols, static linkage).
    if (target.result.cpu.arch == .aarch64 and target.result.os.tag == .linux) {
        const aarch64_check = try buildAarch64Check(b, optimize);
        if (!is_host) {
            const wrapper_check = b.addTest(.{ .name = "wrapper_compile_check", .root_module = opus_mod });
            const ogg_wrapper_check = b.addTest(.{ .name = "ogg_wrapper_compile_check", .root_module = ogg_mod });
            aarch64_check.dependOn(&wrapper_check.step);
            aarch64_check.dependOn(&ogg_wrapper_check.step);
        }
    }

    // Cross-variant checks: x86_64 host only (spec §10: aarch64 is
    // compile and link only; nothing runs there).
    if (target.result.cpu.arch == .x86_64 and target.result.os.tag == .linux) {
        try buildCrossCheck(b, translate_c, optimize, lib, version);
    }
}

/// B10: `-Dsimd=off` builds no SIMD group and defines no SIMD macros.
const SimdOption = enum { on, off };

// ---------------------------------------------------------------------------
// libopus construction (shared by the main build and the cross-check builds).
// ---------------------------------------------------------------------------

const LibOptions = struct {
    name: []const u8,
    target: std.Build.ResolvedTarget,
    simd_enabled: bool,
    optimize: std.builtin.OptimizeMode,
    ubsan: bool,
    version: []const u8,
};

fn buildLibopus(b: *std.Build, opts: LibOptions) *std.Build.Step.Compile {
    const level = sources.selectLevel(opts.target.result, opts.simd_enabled);

    const c_mod = b.createModule(.{
        .target = opts.target,
        .optimize = opts.optimize,
    });
    c_mod.link_libc = true;
    // B2: no C sanitization for the shipped static library. Upstream C code
    // is not written to be UBSan-clean, and a shipped archive must not
    // require the consumer to link Zig's sanitizer runtime (a Debug build
    // with sanitization on would leave __ubsan_* references in libopus.a
    // that break plain `zig cc`/`gcc` consumers). The opt-in -Dubsan build
    // (opts.ubsan) is the instrumented, non-installed CI archive.
    c_mod.sanitize_c = if (opts.ubsan) .full else .off;

    // B3/B4: config.h is generated by the build; HAVE_CONFIG_H and OPUS_BUILD
    // are defined. X2: the level's PRESUME/MAY_HAVE macros plus the
    // stack-allocation macro (VAR_ARRAYS; the pinned tree accepts it and Zig's
    // C compiler supports VLAs on both supported targets).
    const cfg = b.addConfigHeader(.{ .style = .blank, .include_path = "config.h" }, configValues(level, opts.version));
    c_mod.addConfigHeader(cfg);

    // B3: include paths follow upstream 1.6.1 CMakeLists.txt: the public
    // include directory, the tree root, dnn/, celt/, silk/, and silk/float/
    // (sources include e.g. "opus.h", "celt/celt.h", "silk/main.h",
    // "arch.h", "mathops.h", "celt/arm/armcpu.h").
    c_mod.addIncludePath(b.path("third_party/opus/include"));
    c_mod.addIncludePath(b.path("third_party/opus"));
    c_mod.addIncludePath(b.path("third_party/opus/dnn"));
    c_mod.addIncludePath(b.path("third_party/opus/celt"));
    c_mod.addIncludePath(b.path("third_party/opus/silk"));
    c_mod.addIncludePath(b.path("third_party/opus/silk/float"));

    // X3: each group is a separate addCSourceFiles call with its own flags.
    addGroup(b, c_mod, "core", level);
    for (sources.x86GroupsForLevel(level)) |group| {
        addGroup(b, c_mod, group, level);
    }
    if (sources.usesAarch64Neon(level)) {
        addGroup(b, c_mod, "aarch64_neon", level);
    }

    return b.addLibrary(.{
        .name = opts.name,
        .root_module = c_mod,
        .linkage = .static,
    });
}

fn addGroup(b: *std.Build, c_mod: *std.Build.Module, group: []const u8, level: sources.Level) void {
    _ = level;
    const allocator = b.allocator;
    var flags = std.ArrayList([]const u8).empty;
    defer flags.deinit(allocator);
    for (base_c_flags) |f| flags.append(allocator, f) catch @panic("OOM");
    for (sources.flagsForGroup(group)) |f| flags.append(allocator, f) catch @panic("OOM");

    // Source paths in sources.zig are relative to the vendored tree root.
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);
    for (sources.filesForGroup(group)) |path| {
        files.append(allocator, std.fmt.allocPrint(allocator, "{s}/{s}", .{ tree_root, path }) catch @panic("OOM")) catch @panic("OOM");
    }
    c_mod.addCSourceFiles(.{
        .files = files.toOwnedSlice(allocator) catch @panic("OOM"),
        .flags = flags.toOwnedSlice(allocator) catch @panic("OOM"),
    });
}

/// X2: config.h contents per selected level. `void` fields render as a bare
/// `#define NAME`; `?void` fields are absent (undefined) when null.
fn configValues(level: sources.Level, version: []const u8) struct {
    HAVE_CONFIG_H: void = {},
    OPUS_BUILD: void = {},
    /// M1.4: derived from third_party/opus/package_version at configure
    /// time (checkSourceAccounting); never hardcoded.
    PACKAGE_VERSION: []const u8,
    VAR_ARRAYS: void = {},
    /// Suppresses the "compiling without optimization" #pragma message in
    /// debug builds (defined exactly for this purpose upstream).
    OPUS_WILL_BE_SLOW: void = {},
    /// D9 (owner decision, 2026-10-16): defined to match the upstream
    /// defaults (CMake OPUS_HARDENING=ON, autotools --enable-hardening
    /// yes). Adds the pseudostack overflow check and input-validation
    /// assertions; 1.6.1 contains "Fix pseudostack when hardening is
    /// disabled", so the un-hardened path is the less-tested one.
    /// Side effect: celt.c (CELT_C) then compiles celt_fatal, adding one
    /// export to the archive (recorded in the W5 A/B).
    ENABLE_HARDENING: void = {},
    /// 1.6.1 config.h.in macros, all deliberately undefined (M3.1),
    /// rendered as /* #undef X */ by the .blank config style:
    ///  - ENABLE_QEXT off: 96 kHz stays rejected (W3, T10).
    ///  - ENABLE_OSCE_BWE off: the new BWE module is not compiled
    ///    (CMake default OPUS_OSCE=OFF).
    ///  - ENABLE_RES24 off: matches the CMake build (autotools defaults
    ///    it on, but it only affects fixed-point internal resolution,
    ///    which this float build does not compile).
    ///  - ENABLE_OPUS_CUSTOM_API off: keeps opus_custom.h contents out
    ///    (#if defined(CUSTOM_MODES) || defined(ENABLE_OPUS_CUSTOM_API)).
    ///  - HAVE_ELF_AUX_INFO off: correct for Linux/glibc (used only in
    ///    celt/arm/armcpu.c, which is excluded).
    ENABLE_OSCE_BWE: ?void = null,
    ENABLE_QEXT: ?void = null,
    ENABLE_RES24: ?void = null,
    ENABLE_OPUS_CUSTOM_API: ?void = null,
    HAVE_ELF_AUX_INFO: ?void = null,
    OPUS_X86_MAY_HAVE_SSE: ?void = null,
    OPUS_X86_PRESUME_SSE: ?void = null,
    OPUS_X86_MAY_HAVE_SSE2: ?void = null,
    OPUS_X86_PRESUME_SSE2: ?void = null,
    OPUS_X86_MAY_HAVE_SSE4_1: ?void = null,
    OPUS_X86_PRESUME_SSE4_1: ?void = null,
    OPUS_X86_MAY_HAVE_AVX2: ?void = null,
    OPUS_X86_PRESUME_AVX2: ?void = null,
    OPUS_ARM_MAY_HAVE_NEON_INTR: ?void = null,
    OPUS_ARM_PRESUME_NEON_INTR: ?void = null,
} {
    return .{
        .PACKAGE_VERSION = version,
        .OPUS_X86_MAY_HAVE_SSE = mayHave(level, .{ .x86_sse2, .x86_sse4_1, .x86_avx2 }),
        .OPUS_X86_PRESUME_SSE = mayHave(level, .{ .x86_sse2, .x86_sse4_1, .x86_avx2 }),
        .OPUS_X86_MAY_HAVE_SSE2 = mayHave(level, .{ .x86_sse2, .x86_sse4_1, .x86_avx2 }),
        .OPUS_X86_PRESUME_SSE2 = mayHave(level, .{ .x86_sse2, .x86_sse4_1, .x86_avx2 }),
        .OPUS_X86_MAY_HAVE_SSE4_1 = mayHave(level, .{ .x86_sse4_1, .x86_avx2 }),
        .OPUS_X86_PRESUME_SSE4_1 = mayHave(level, .{ .x86_sse4_1, .x86_avx2 }),
        .OPUS_X86_MAY_HAVE_AVX2 = mayHave(level, .{.x86_avx2}),
        .OPUS_X86_PRESUME_AVX2 = mayHave(level, .{.x86_avx2}),
        .OPUS_ARM_MAY_HAVE_NEON_INTR = mayHave(level, .{.aarch64_neon}),
        .OPUS_ARM_PRESUME_NEON_INTR = mayHave(level, .{.aarch64_neon}),
    };
}

fn mayHave(level: sources.Level, levels: anytype) ?void {
    inline for (levels) |l| {
        if (level == l) return {};
    }
    return null;
}

/// B8: translate the vendored public header with the pinned translate-c
/// version. The include path covers every header opus.h includes
/// (opus_types.h, opus_defines.h).
fn translateOpusHeader(
    b: *std.Build,
    translate_c: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const translator: Translator = .init(translate_c, .{
        .name = "opus_c",
        .c_source_file = b.path("third_party/opus/include/opus.h"),
        .target = target,
        .optimize = optimize,
        .warnings = .show,
    });
    translator.addIncludePath(b.path("third_party/opus/include"));
    return translator.mod;
}

// ---------------------------------------------------------------------------
// libogg 1.3.6, framing only (third_party/ogg).
// ---------------------------------------------------------------------------

/// Builds the vendored libogg framing layer into a static library.
/// Only `src/framing.c` is compiled (with `crctable.h`).
/// `config_types.h` does not exist in the source tree; it is generated
/// here from <stdint.h> (as libogg's configure would). `HAVE_CONFIG_H`
/// is deliberately not defined, so `framing.c` does not look for a
/// `config.h`.
/// Generates the `ogg/config_types.h` libogg expects its configure
/// step to produce (stdint-based integer types), as a build artifact.
fn oggConfigTypes(b: *std.Build) *std.Build.Step.WriteFile {
    return b.addWriteFile("ogg/config_types.h", "#ifndef __CONFIG_TYPES_H__\n#define __CONFIG_TYPES_H__\n\n" ++
        "#include <stdint.h>\n\n" ++
        "typedef int16_t ogg_int16_t;\n" ++
        "typedef uint16_t ogg_uint16_t;\n" ++
        "typedef int32_t ogg_int32_t;\n" ++
        "typedef uint32_t ogg_uint32_t;\n" ++
        "typedef int64_t ogg_int64_t;\n" ++
        "typedef uint64_t ogg_uint64_t;\n\n" ++
        "#endif\n");
}

fn buildLibOgg(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const c_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
    });
    c_mod.link_libc = true;
    c_mod.sanitize_c = .off;

    const config_types = oggConfigTypes(b);
    c_mod.addIncludePath(config_types.getDirectory());
    c_mod.addIncludePath(b.path("third_party/ogg/include"));
    c_mod.addCSourceFiles(.{
        .files = &.{"third_party/ogg/src/framing.c"},
        .flags = &.{"-fno-strict-aliasing"},
    });
    return b.addLibrary(.{
        .name = "ogg",
        .root_module = c_mod,
        .linkage = .static,
    });
}

/// Translates the vendored libogg public header (ogg/ogg.h, which
/// pulls in os_types.h; the generated config_types.h only matters
/// for compiling framing.c, not for the header translation).
fn translateOggHeader(
    b: *std.Build,
    translate_c: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const translator: Translator = .init(translate_c, .{
        .name = "ogg_c",
        .c_source_file = b.path("third_party/ogg/include/ogg/ogg.h"),
        .target = target,
        .optimize = optimize,
        .warnings = .show,
    });
    translator.addIncludePath(b.path("third_party/ogg/include"));
    translator.addIncludePath(oggConfigTypes(b).getDirectory());
    return translator.mod;
}

/// T3: the C example links the static library and uses only the public API
/// (includes <opus/opus.h>, resolved against the emitted include tree, which
/// mirrors the installed include/opus/ layout). `headers` is the include
/// tree of the library that installs the public headers (for cross-check
/// variants, the main library's tree - the variant libraries do not install
/// headers themselves).
fn buildCExample(
    b: *std.Build,
    lib: *std.Build.Step.Compile,
    headers: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const c_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
    });
    c_mod.link_libc = true;
    // The public headers are consumed in the canonical <opus/opus.h> form
    // (spec B5): the emitted include tree contains exactly the installed
    // include/opus/ layout.
    c_mod.addIncludePath(headers);
    c_mod.addCSourceFiles(.{
        .files = &.{"c/main.c"},
        .flags = &.{"-fno-strict-aliasing"},
    });
    const exe = b.addExecutable(.{
        .name = "opus_c_example",
        .root_module = c_mod,
    });
    exe.root_module.linkLibrary(lib);
    return exe;
}

// ---------------------------------------------------------------------------
// B2: external-consumer linkability check.
// ---------------------------------------------------------------------------

/// Compiles and runs c/external_consumer.c against the library's emitted
/// include tree and archive - outside the build graph, the way a real C
/// consumer would link the library. A foreign toolchain (gcc, proven to
/// work) or `zig cc` both qualify; `zig cc` is used because it is
/// guaranteed to be present. Part of the default build (which in 0.17 is
/// the install step itself, so the check consumes the generated files
/// directly rather than depending on the install step, which would be a
/// loop).
fn addExternalConsumerCheck(b: *std.Build, lib: *std.Build.Step.Compile) void {
    // Flat file under the cache root (zig cc does not create parent
    // directories for -o); referenced via the cache-root handle so it
    // follows --cache-dir.
    const out_bin = std.Build.LazyPath{ .relative = .{ .base = .local_cache, .sub_path = "external_consumer" } };

    // Compile: <zig> cc -O1 -fno-strict-aliasing -I<include tree>
    //            c/external_consumer.c <libopus.a> -lm -o <out_bin>
    const compile = std.Build.Step.Run.create(b, "external consumer check");
    compile.addFileArg(std.Build.LazyPath.zig_exe);
    compile.addArg("cc");
    compile.addArg("-O1");
    compile.addArg("-fno-strict-aliasing");
    compile.addPrefixedFileArg("-I", lib.getEmittedIncludeTree());
    compile.addFileArg(b.path("c/external_consumer.c"));
    compile.addFileArg(lib.getEmittedBin());
    compile.addArg("-lm");
    compile.addArg("-o");
    compile.addFileArg(out_bin);

    // Execute the compiled consumer.
    const execute = std.Build.Step.Run.create(b, "run external consumer");
    execute.addFileArg(out_bin);
    execute.step.dependOn(&compile.step);

    b.default_step.dependOn(&execute.step);
}

// ---------------------------------------------------------------------------
// aarch64: automated compile-and-link artifact checks (T1/T3 evidence).
// ---------------------------------------------------------------------------

/// `zig build aarch64-check` (aarch64-linux targets): verifies the
/// installed aarch64 artifacts the way the spec requires as evidence -
/// AArch64 machine type (readelf -h), the six NEON-intrinsics objects in
/// the archive, the required/forbidden symbol set (nm), and static
/// linkage (readelf -d: no NEEDED libopus). The checker itself runs on
/// the host; nothing aarch64 is executed.
fn buildAarch64Check(b: *std.Build, optimize: std.builtin.OptimizeMode) !*std.Build.Step {
    const check = b.step("aarch64-check", "Verify the aarch64 artifacts: AArch64 machine type, NEON objects, required/forbidden symbols, static linkage.");

    const checker = b.addExecutable(.{
        .name = "aarch64_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/aarch64_check.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run = b.addRunArtifact(checker);
    const archive = std.Build.LazyPath{ .relative = .{ .base = .install_prefix, .sub_path = "lib/libopus.a" } };
    const example = std.Build.LazyPath{ .relative = .{ .base = .install_prefix, .sub_path = "bin/opus_c_example" } };
    run.addFileArg(archive);
    run.addFileArg(example);
    run.step.dependOn(b.getInstallStep());
    check.dependOn(&run.step);
    return check;
}

// ---------------------------------------------------------------------------
// S3: source-file accounting.
// ---------------------------------------------------------------------------

fn checkSourceAccounting(b: *std.Build) ![]const u8 {
    const allocator = b.allocator;

    // All grouped files, keyed by path.
    var grouped = std.StringHashMap(bool).init(allocator);
    defer grouped.deinit();
    inline for (sources.allGroups) |entry| {
        for (entry[1]) |path| {
            const result = try grouped.getOrPut(path);
            if (result.found_existing) {
                return sourceError("file {s} is listed in more than one group", .{path});
            }
        }
    }

    // All excluded files.
    var excluded = std.StringHashMap(bool).init(allocator);
    defer excluded.deinit();
    for (sources.excluded) |entry| {
        const result = try excluded.getOrPut(entry[0]);
        if (result.found_existing) {
            return sourceError("file {s} is listed in excluded more than once", .{entry[0]});
        }
        if (grouped.contains(entry[0])) {
            return sourceError("file {s} is both grouped and excluded", .{entry[0]});
        }
    }

    // Walk the vendored tree and account for every .c and .s file.
    // (0.17: file system access goes through std.Io.)
    //
    // Relative to the package build root (b.root), not the current
    // working directory: this function also runs when zopus is consumed
    // as a path dependency from another project (examples/wavopus),
    // where the configurer's CWD is the consumer's directory.
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = std.Build.Cache.Path.openDir(b.root, io, tree_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return sourceError("vendored tree not found: third_party/opus", .{}),
        else => return err,
    };
    defer root.close(io);
    var walker = try root.walk(allocator);
    defer walker.deinit();
    var entry = walker.next(io) catch |err| switch (err) {
        // A subdirectory we cannot open (permissions) cannot hide a
        // top-level .c/.s/.S file; skip it.
        error.AccessDenied => null,
        else => return err,
    };
    while (entry != null) {
        const e = entry.?;
        const path = e.path;
        if (e.kind == .file and
            (std.mem.endsWith(u8, path, ".c") or
                std.mem.endsWith(u8, path, ".s") or
                std.mem.endsWith(u8, path, ".S")))
        {
            if (!grouped.contains(path) and !excluded.contains(path)) {
                return sourceError("file {s} is in neither a build group nor the excluded list (S3)", .{path});
            }
        }
        entry = walker.next(io) catch |err| switch (err) {
            error.AccessDenied => null,
            else => return err,
        };
    }

    // Grouped/excluded entries must exist in the tree.
    try assertAllExist(b, io, grouped, "build group");
    try assertAllExist(b, io, excluded, "excluded list");

    // M1.4: derive PACKAGE_VERSION from the vendored tree's package_version
    // file (PACKAGE_VERSION="X.Y.Z"). A hardcoded constant would let a stale
    // build.zig make the library report the wrong version through
    // opus_get_version_string().
    const pv = root.readFileAlloc(io, "package_version", allocator, .unlimited) catch |err|
        return sourceError("cannot read {s}/package_version: {s}", .{ tree_root, @errorName(err) });
    defer allocator.free(pv);
    const marker = "PACKAGE_VERSION=\"";
    const start = std.mem.indexOfPos(u8, pv, 0, marker) orelse
        return sourceError("package_version does not define PACKAGE_VERSION", .{});
    const after = start + marker.len;
    const end = std.mem.indexOfScalarPos(u8, pv, after, '"') orelse
        return sourceError("package_version: unterminated PACKAGE_VERSION", .{});
    const raw = pv[after..end];
    if (!isXyzVersion(raw)) {
        return sourceError("package_version: PACKAGE_VERSION {s} is not X.Y.Z", .{raw});
    }
    return allocator.dupe(u8, raw);
}

fn isXyzVersion(s: []const u8) bool {
    var part: u32 = 0;
    var digits: u32 = 0;
    for (s) |c| {
        if (c == '.') {
            if (part == 2 or digits == 0) return false;
            part += 1;
            digits = 0;
        } else if (c >= '0' and c <= '9') {
            digits += 1;
        } else {
            return false;
        }
    }
    return part == 2 and digits > 0;
}

fn assertAllExist(b: *std.Build, io: std.Io, map: anytype, what: []const u8) !void {
    var it = map.iterator();
    while (it.next()) |entry| {
        const rel = entry.key_ptr.*;
        const path = std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ tree_root, rel }) catch @panic("OOM");
        defer std.heap.page_allocator.free(path);
        _ = std.Build.Cache.Path.statFile(b.root, io, path) catch |err| switch (err) {
            error.FileNotFound => return sourceError("{s} entry {s} does not exist in the tree", .{ what, rel }),
            else => return err,
        };
    }
}

fn sourceError(comptime fmt: []const u8, args: anytype) error{SourceAccountingFailed} {
    std.debug.print("source accounting error: " ++ fmt ++ "\n", args);
    return error.SourceAccountingFailed;
}

// ---------------------------------------------------------------------------
// Cross-variant build and checks (x86_64 host; spec §10).
// ---------------------------------------------------------------------------

const Variant = struct {
    name: []const u8,
    cpu_model: *const std.Target.Cpu.Model,
    simd_enabled: bool,
};

const linux_os = std.Target.Os{ .tag = .linux, .version_range = .{ .none = {} } };

const x8664_variants = [_]Variant{
    .{ .name = "baseline", .cpu_model = std.Target.Cpu.Model.baseline(.x86_64, linux_os), .simd_enabled = true },
    .{ .name = "v2", .cpu_model = &std.Target.x86.cpu.x86_64_v2, .simd_enabled = true },
    .{ .name = "v3", .cpu_model = &std.Target.x86.cpu.x86_64_v3, .simd_enabled = true },
    .{ .name = "v4", .cpu_model = &std.Target.x86.cpu.x86_64_v4, .simd_enabled = true },
    .{ .name = "reference", .cpu_model = std.Target.Cpu.Model.baseline(.x86_64, linux_os), .simd_enabled = false },
};

fn buildCrossCheck(b: *std.Build, translate_c: *std.Build.Dependency, optimize: std.builtin.OptimizeMode, main_lib: *std.Build.Step.Compile, version: []const u8) !void {
    const cross = b.step("cross-check", "Build all x86_64 SIMD levels + the -Dsimd=off reference; run their tests and the T3/T3-ext/T7/T8 cross-build checks.");

    const runner_exe = b.addExecutable(.{
        .name = "cross_runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/cross_runner.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });

    const run = b.addRunArtifact(runner_exe);

    // T3-ext inputs: the zig binary, the canonical include tree (opus/*.h;
    // identical across variants), and the external-consumer source.
    run.addFileArg(std.Build.LazyPath.zig_exe);
    run.addFileArg(main_lib.getEmittedIncludeTree());
    run.addFileArg(b.path("c/external_consumer.c"));

    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(b.allocator);

    for (x8664_variants) |variant| {
        const query = std.Target.Query{
            .cpu_arch = .x86_64,
            .cpu_model = .{ .explicit = variant.cpu_model },
            .os_tag = .linux,
            .abi = .gnu,
        };
        const target = b.resolveTargetQuery(query);

        const lib_name = std.fmt.allocPrint(b.allocator, "opus_{s}", .{variant.name}) catch @panic("OOM");
        const lib = buildLibopus(b, .{
            .name = lib_name,
            .target = target,
            .simd_enabled = variant.simd_enabled,
            .optimize = optimize,
            .ubsan = false,
            .version = version,
        });
        const opus_c = translateOpusHeader(b, translate_c, target, optimize);
        const opus_mod = b.createModule(.{
            .root_source_file = b.path("src/opus.zig"),
            .target = target,
            .optimize = optimize,
        });
        opus_mod.addImport("opus_c", opus_c);
        opus_mod.link_libc = true;

        // Per-variant ogg module (vendored libogg framing + binding),
        // exercised by the per-variant ogg test suite below.
        const ogg_lib = buildLibOgg(b, target, optimize);
        const ogg_c = translateOggHeader(b, translate_c, target, optimize);
        const ogg_mod = b.createModule(.{
            .root_source_file = b.path("src/ogg.zig"),
            .target = target,
            .optimize = optimize,
        });
        ogg_mod.addImport("opus", opus_mod);
        ogg_mod.addImport("ogg_c", ogg_c);
        ogg_mod.link_libc = true;

        // Per-variant tests (T2, T4, T6 at this level).
        const sources_mod = b.createModule(.{
            .root_source_file = b.path("build/sources.zig"),
            .target = target,
            .optimize = optimize,
        });
        const test_mod = b.createModule(.{
            .root_source_file = b.path("tests/test.zig"),
            .target = target,
            .optimize = optimize,
        });
        test_mod.addImport("opus", opus_mod);
        test_mod.addImport("opus_c", opus_c);
        test_mod.addImport("sources", sources_mod);
        // T9 golden hashes apply only to the baseline variant with SIMD
        // on in Debug (same kernels as the default host build). The
        // other variants run the suite without the golden assertions
        // (and without T9's file I/O, so parallel test steps cannot
        // race on a shared temp dir).
        const test_config_options = b.addOptions();
        std.Build.Step.Options.addOption(test_config_options, bool, "check_golden_hashes", variant.simd_enabled and
            variant.cpu_model == std.Target.Cpu.Model.baseline(.x86_64, linux_os) and
            optimize == .debug);
        test_mod.addOptions("test_config", test_config_options);
        test_mod.linkLibrary(lib);
        const test_name = std.fmt.allocPrint(b.allocator, "test_{s}", .{variant.name}) catch @panic("OOM");
        const tests = b.addTest(.{ .name = test_name, .root_module = test_mod });
        const run_tests = b.addRunArtifact(tests);
        cross.dependOn(&run_tests.step);

        // Per-variant ogg tests (round trips, positions, seek, damage).
        const ogg_test_mod = b.createModule(.{
            .root_source_file = b.path("tests/ogg_test.zig"),
            .target = target,
            .optimize = optimize,
        });
        ogg_test_mod.addImport("opus", opus_mod);
        ogg_test_mod.addImport("ogg", ogg_mod);
        ogg_test_mod.addImport("ogg_c", ogg_c);
        ogg_test_mod.linkLibrary(lib);
        ogg_test_mod.linkLibrary(ogg_lib);
        const ogg_test_name = std.fmt.allocPrint(b.allocator, "ogg_test_{s}", .{variant.name}) catch @panic("OOM");
        const ogg_tests = b.addTest(.{ .name = ogg_test_name, .root_module = ogg_test_mod });
        const run_ogg_tests = b.addRunArtifact(ogg_tests);
        cross.dependOn(&run_ogg_tests.step);

        // Per-variant harness (encode/decode/hash entry points for T7/T8).
        const harness_name = std.fmt.allocPrint(b.allocator, "harness_{s}", .{variant.name}) catch @panic("OOM");
        const harness = b.addExecutable(.{
            .name = harness_name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/harness.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        harness.root_module.addImport("opus", opus_mod);
        harness.root_module.linkLibrary(lib);
        run.addArtifactArg(harness);

        // Per-variant C example (T3 hash comparison, nm/ldd checks). The
        // variant libraries do not install headers, so the C example uses
        // the main library's emitted include tree (identical headers).
        const c_example = buildCExample(b, lib, main_lib.getEmittedIncludeTree(), target, optimize);
        run.addArtifactArg(c_example);

        // The static archive itself (T1 nm symbol checks).
        run.addFileArg(lib.getEmittedBin());

        names.append(b.allocator, variant.name) catch @panic("OOM");
    }

    // Tell the runner which variant each artifact belongs to and where the
    // reference build is.
    for (names.items) |name| run.addArg(name);
    run.addArg("reference");

    cross.dependOn(&run.step);
}
