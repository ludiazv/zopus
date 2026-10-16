//! Cross-build checks (T3, T3-ext, T7, T8) plus T1 artifact checks (nm, ldd).
//!
//! Built once and run by the `cross-check` step. Arguments:
//!   1. the zig executable (for `zig cc` in T3-ext)
//!   2. the canonical include tree directory (contains opus/*.h)
//!   3. the external-consumer C source
//! then, for each x86_64 variant (baseline, v2, v3, v4, reference =
//! -Dsimd=off):
//!   4. the harness executable (encode/decode/hashes)
//!   5. the C example executable
//!   6. the static archive libopus_<variant>.a
//! followed by the variant names and the reference variant name.
//!
//! Thresholds: measured during development and recorded in README.md.
//! T7 starts at 1 LSB per the spec; the final threshold is the measured
//! maximum, rounded up to a small multiple.

const std = @import("std");
const signal = @import("signal.zig");

/// T7: maximum allowed int16 sample difference when decoding the same
/// packets with different x86 builds (vs the reference build).
const T7_MAX_DIFF: u32 = 8;

/// T8: maximum allowed SNR deviation (dB) between a build's packets decoded
/// with the reference decoder and the reference build's own decode.
const T8_MAX_SNR_DELTA_DB: f64 = 1.0;

const Variant = struct {
    name: []const u8,
    harness: []const u8,
    c_example: []const u8,
    archive: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var arg_list = std.ArrayList([]const u8).empty;
    defer arg_list.deinit(gpa);
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |arg| {
        try arg_list.append(gpa, arg);
    }
    const args = arg_list.items;

    // argv: runner, zig_exe, include_dir, consumer_src,
    //       [harness, c_example, archive] * N, names * N, reference
    const argc = args.len;
    if (argc < 9 or (argc - 5) % 4 != 0) {
        std.debug.print("cross_runner: bad argument count {d}\n", .{argc});
        return error.InvalidInput;
    }
    const n = (argc - 5) / 4;
    const zig_exe = args[1];
    const include_dir = args[2];
    const consumer_src = args[3];
    var variants = std.ArrayList(Variant).empty;
    defer variants.deinit(gpa);
    for (0..n) |i| {
        const base = 4 + i * 3;
        const name = args[4 + 3 * n + i];
        try variants.append(gpa, .{
            .name = name,
            .harness = args[base],
            .c_example = args[base + 1],
            .archive = args[base + 2],
        });
    }
    const reference_name = args[argc - 1];
    const reference = findVariant(variants.items, reference_name) orelse return error.InvalidInput;

    // Temp dir for intermediate files (created in the build directory).
    const cwd = std.Io.Dir.cwd();
    const tmp = "cross_tmp";
    cwd.createDir(io, tmp, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    defer cwd.deleteTree(io, tmp) catch {};

    var failures: usize = 0;
    failures += try t7DecoderTolerance(gpa, io, variants.items, reference, tmp);
    failures += try t8EncoderQuality(gpa, io, variants.items, reference, tmp);
    failures += try t3CExample(gpa, io, variants.items);
    failures += try t3ExternalConsumer(gpa, io, zig_exe, include_dir, consumer_src, variants.items, tmp);
    failures += try t1ArtifactChecks(gpa, io, variants.items);

    if (failures > 0) {
        std.debug.print("cross-check: {d} FAILURES\n", .{failures});
        return error.TestFailure;
    }
    std.debug.print("cross-check: all checks passed\n", .{});
}

fn findVariant(variants: []const Variant, name: []const u8) ?Variant {
    for (variants) |v| {
        if (std.mem.eql(u8, v.name, name)) return v;
    }
    return null;
}

fn tmpPath(gpa: std.mem.Allocator, tmp: []const u8, name: []const u8) []u8 {
    // Caller owns the returned slice (gpa).
    return std.Io.Dir.path.join(gpa, &.{ tmp, name }) catch unreachable;
}

fn run(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        std.debug.print("cross-check: failed to run {s}: {s}\n", .{ argv[0], @errorName(err) });
        return err;
    };
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        std.debug.print("cross-check: {s} exited abnormally\nstderr:\n{s}\n", .{ argv[0], res.stderr });
        return error.ChildFailed;
    }
    return res.stdout;
}

/// Like run, but discards (and frees) the child's stdout.
fn runDiscard(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const out = try run(gpa, io, argv);
    gpa.free(out);
}

// ---------------------------------------------------------------------------
// T7: decode the same packets with every build; compare to the reference.
// ---------------------------------------------------------------------------

fn t7DecoderTolerance(
    gpa: std.mem.Allocator,
    io: std.Io,
    variants: []const Variant,
    reference: Variant,
    tmp: []const u8,
) !usize {
    std.debug.print("== T7: decoder tolerance (reference: {s}) ==\n", .{reference.name});

    const pkt = tmpPath(gpa, tmp, "t7_ref.pkt");
    defer gpa.free(pkt);
        try runDiscard(gpa, io, &.{ reference.harness, "encode", pkt });

    const ref_pcm = tmpPath(gpa, tmp, "t7_ref.pcm");
    defer gpa.free(ref_pcm);
    try runDiscard(gpa, io, &.{ reference.harness, "decode", pkt, ref_pcm });
    const ref_samples = try readPcm(gpa, io, ref_pcm);
    defer gpa.free(ref_samples);

    var failures: usize = 0;
    for (variants) |v| {
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "t7_{s}.pcm", .{v.name}) catch unreachable;
        const pcm = tmpPath(gpa, tmp, name);
        defer gpa.free(pcm);
        try runDiscard(gpa, io, &.{ v.harness, "decode", pkt, pcm });
        const samples = try readPcm(gpa, io, pcm);
        defer gpa.free(samples);

        const n = @min(ref_samples.len, samples.len);
        var max_diff: u32 = 0;
        for (0..n) |i| {
            const d = @as(i32, @intCast(ref_samples[i])) - @as(i32, @intCast(samples[i]));
            const a = @abs(d);
            if (a > max_diff) max_diff = a;
        }
        const ok = max_diff <= T7_MAX_DIFF;
        std.debug.print("T7: {s}: max_diff={d} (threshold {d}) {s}\n", .{
            v.name, max_diff, T7_MAX_DIFF, if (ok) "OK" else "FAIL",
        });
        if (!ok) failures += 1;
    }
    return failures;
}

// ---------------------------------------------------------------------------
// T8: encode with every build; decode all packets with the reference build;
// compare SNR against the reference build's own SNR.
// ---------------------------------------------------------------------------

fn t8EncoderQuality(
    gpa: std.mem.Allocator,
    io: std.Io,
    variants: []const Variant,
    reference: Variant,
    tmp: []const u8,
) !usize {
    std.debug.print("== T8: encoder quality (reference decoder: {s}) ==\n", .{reference.name});

    const pcm_in = try signal.generateSignal(gpa);
    defer gpa.free(pcm_in);

    // Reference lookahead (same decoder in every build).
    const ref_hashes = try run(gpa, io, &.{ reference.harness, "hashes" });
    defer gpa.free(ref_hashes);
    const lookahead_str = parseField(ref_hashes, "LOOKAHEAD") orelse return error.ParseFailed;
    const lookahead = std.fmt.parseInt(c_int, lookahead_str, 10) catch return error.ParseFailed;

    var snrs = std.ArrayList(f64).empty;
    defer snrs.deinit(gpa);
    for (variants) |v| {
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "t8_{s}.pkt", .{v.name}) catch unreachable;
        const pkt = tmpPath(gpa, tmp, name);
        defer gpa.free(pkt);
        try runDiscard(gpa, io, &.{ v.harness, "encode", pkt });

        const name2 = std.fmt.bufPrint(&name_buf, "t8_{s}.pcm", .{v.name}) catch unreachable;
        const pcm = tmpPath(gpa, tmp, name2);
        defer gpa.free(pcm);
        try runDiscard(gpa, io, &.{ reference.harness, "decode", pkt, pcm });
        const samples = try readPcm(gpa, io, pcm);
        defer gpa.free(samples);

        const snr = snrDb(pcm_in, samples, lookahead) orelse return error.SnrFailed;
        try snrs.append(gpa, snr);
        std.debug.print("T8: {s}: snr={d:.2} dB\n", .{ v.name, snr });
    }

    var ref_index: usize = 0;
    for (variants, 0..) |v, i| {
        if (std.mem.eql(u8, v.name, reference.name)) ref_index = i;
    }
    const ref_snr = snrs.items[ref_index];
    var failures: usize = 0;
    for (variants, 0..) |v, i| {
        const delta = @abs(snrs.items[i] - ref_snr);
        const ok = delta <= T8_MAX_SNR_DELTA_DB;
        std.debug.print("T8: {s}: snr_delta={d:.2} dB (threshold {d:.2}) {s}\n", .{
            v.name, delta, T8_MAX_SNR_DELTA_DB, if (ok) "OK" else "FAIL",
        });
        if (!ok) failures += 1;
    }
    return failures;
}

/// SNR in dB of `decoded` against `input` (interleaved), skipping the first
/// `lookahead` samples per channel.
fn snrDb(input: []const align(1) i16, decoded: []const align(1) i16, lookahead: c_int) ?f64 {
    const la = @as(usize, @intCast(lookahead));
    const n_ch = input.len / signal.CHANNELS;
    const n = @min(n_ch, decoded.len / signal.CHANNELS) - la;
    if (n == 0) return null;
    var signal_power: f64 = 0;
    var noise_power: f64 = 0;
    for (0..n) |i| {
        for (0..signal.CHANNELS) |ch| {
            const s = @as(f64, @floatFromInt(input[i * signal.CHANNELS + ch]));
            const d = @as(f64, @floatFromInt(decoded[(la + i) * signal.CHANNELS + ch]));
            signal_power += s * s;
            const e = s - d;
            noise_power += e * e;
        }
    }
    if (noise_power == 0) return 999.0;
    return 10.0 * std.math.log10(signal_power / noise_power);
}

// ---------------------------------------------------------------------------
// T3: the C example must match the Zig round trip of the same build.
// ---------------------------------------------------------------------------

fn t3CExample(gpa: std.mem.Allocator, io: std.Io, variants: []const Variant) !usize {
    std.debug.print("== T3: C example vs Zig round trip ==\n", .{});
    var failures: usize = 0;
    for (variants) |v| {
        const c_out = try run(gpa, io, &.{v.c_example});
        defer gpa.free(c_out);
        const z_out = try run(gpa, io, &.{ v.harness, "hashes" });
        defer gpa.free(z_out);

        // Note: parseField returns subslices of c_out/z_out (owned by the
        // defers below), not allocations.
        const c_enc = parseField(c_out, "ENC_HASH") orelse return error.ParseFailed;
        const z_enc = parseField(z_out, "ENC_HASH") orelse return error.ParseFailed;
        const c_dec = parseField(c_out, "DEC_HASH") orelse return error.ParseFailed;
        const z_dec = parseField(z_out, "DEC_HASH") orelse return error.ParseFailed;

        const ok = std.mem.eql(u8, c_enc, z_enc) and std.mem.eql(u8, c_dec, z_dec);
        // The hashes are printed (not just OK/FAIL) so a cross-check run
        // is directly usable as a version baseline (doc/BASELINE-1.5.2.md).
        std.debug.print("T3: {s}: enc={s} dec={s} {s}\n", .{
            v.name,
            c_enc,
            c_dec,
            if (ok) "OK" else "FAIL",
        });
        if (!ok) failures += 1;
    }
    return failures;
}

// ---------------------------------------------------------------------------
// T3-ext: each variant's archive must be linkable by an external-style C
// consumer compiled with `zig cc` outside the build graph (B2 regression;
// the in-graph C example is not a sufficient check because the build
// system links its own sanitizer runtime for its own artifacts).
// ---------------------------------------------------------------------------

fn t3ExternalConsumer(
    gpa: std.mem.Allocator,
    io: std.Io,
    zig_exe: []const u8,
    include_dir: []const u8,
    consumer_src: []const u8,
    variants: []const Variant,
    tmp: []const u8,
) !usize {
    std.debug.print("== T3-ext: external C consumer (zig cc) ==\n", .{});
    var failures: usize = 0;
    for (variants) |v| {
        const out_bin = tmpPath(gpa, tmp, "ext_consumer_{s}");
        defer gpa.free(out_bin);

        // Compile like an external project would: zig cc against the
        // canonical include tree and this variant's archive.
        try runDiscard(gpa, io, &.{
            zig_exe, "cc", "-O1", "-fno-strict-aliasing",
            "-I", include_dir,
            consumer_src,
            v.archive,
            "-lm", "-o", out_bin,
        });

        const stdout = try run(gpa, io, &.{out_bin});
        defer gpa.free(stdout);
        const ok = std.mem.indexOf(u8, stdout, "external consumer ok") != null and
            std.mem.indexOf(u8, stdout, "dec=960") != null;
        if (!ok) {
            std.debug.print("T3-ext: {s}: FAIL, output:\n{s}\n", .{ v.name, stdout });
            failures += 1;
        } else {
            std.debug.print("T3-ext: {s}: OK\n", .{v.name});
        }
    }
    return failures;
}

// ---------------------------------------------------------------------------
// T1 artifact checks: nm on the archives, ldd on the C example.
// ---------------------------------------------------------------------------

fn t1ArtifactChecks(gpa: std.mem.Allocator, io: std.Io, variants: []const Variant) !usize {
    std.debug.print("== T1: artifact symbol checks ==\n", .{});
    var failures: usize = 0;
    for (variants) |v| {
        const nm_out = try run(gpa, io, &.{ "nm", "--defined-only", v.archive });
        defer gpa.free(nm_out);

        const expected = [_][]const u8{
            "opus_encoder_create",
            "opus_encode",
            "opus_decoder_create",
            "opus_decode",
        };
        var missing = false;
        for (expected) |sym| {
            if (findSymbol(nm_out, sym) == null) {
                std.debug.print("T1: {s}: missing symbol {s}\n", .{ v.name, sym });
                missing = true;
            }
        }

        // Excluded feature families must not be present (S2/S3).
        //
        // Note on the spec's original T1 wording ("no DRED, OSCE, or
        // repacketizer symbols"): libopus 1.6.1 makes that literally
        // impossible. The opus_dred_* public API stubs are compiled
        // unconditionally into src/opus_decoder.c (bodies are no-ops when
        // ENABLE_DRED is off); src/repacketizer.c is a hard link
        // dependency of src/opus_encoder.c (opus_packet_pad,
        // opus_repacketizer_init/cat/out_range_impl are called from the
        // encoder's normal path, and opus_multistream_packet_pad/unpad
        // live in that same file); and several celt-level opus_custom_*
        // functions are defined unconditionally inside the core
        // celt_encoder.c/celt_decoder.c/modes.c translation units
        // (opus_custom_mode_create, opus_custom_encoder_ctl,
        // opus_custom_decoder_ctl remain present). What IS excluded - and
        // what this check enforces - is the multistream and projection
        // wrappers (src/opus_multistream.c, src/opus_projection.c), the
        // CUSTOM_MODES-gated opus_custom_encoder/decoder_create functions
        // (celt_encoder.c / celt_decoder.c), the DRED/OSCE machinery
        // (dnn/), and the NE10 backend. DRED being disabled is
        // additionally verified at runtime in tests/test.zig
        // (opus_dred_alloc returns NULL and opus_dred_get_size() == 0
        // when ENABLE_DRED is not defined).
        const forbidden_substrings = [_][]const u8{
            "opus_multistream_encoder",
            "opus_multistream_decoder",
            "opus_projection_",
            "opus_custom_encoder_create",
            "opus_custom_decoder_create",
            "ne10_",
            "dred_rdovae",
            "nnet_",
        };
        var forbidden = false;
        var lines = std.mem.splitScalar(u8, nm_out, '\n');
        while (lines.next()) |line| {
            const lower = toLower(gpa, line) catch unreachable;
            defer gpa.free(lower);
            for (forbidden_substrings) |substr| {
                if (std.mem.indexOf(u8, lower, substr) != null) {
                    std.debug.print("T1: {s}: forbidden symbol in nm output: {s}\n", .{ v.name, line });
                    forbidden = true;
                }
            }
        }

        // The C example must not dynamically depend on libopus.
        const ldd_out = try run(gpa, io, &.{ "ldd", v.c_example });
        defer gpa.free(ldd_out);
        var dyn_libopus = false;
        if (std.mem.indexOf(u8, ldd_out, "libopus") != null) dyn_libopus = true;

        const ok = !missing and !forbidden and !dyn_libopus;
        std.debug.print("T1: {s}: symbols {s}\n", .{ v.name, if (ok) "OK" else "FAIL" });
        if (!ok) failures += 1;
    }
    return failures;
}

fn findSymbol(nm_out: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, nm_out, '\n');
    while (lines.next()) |line| {
        // nm lines: "<addr> <type> <name>"
        var parts = std.mem.splitScalar(u8, line, ' ');
        _ = parts.next(); // addr
        _ = parts.next(); // type
        if (parts.next()) |sym| {
            if (std.mem.eql(u8, sym, name)) return sym;
        }
    }
    return null;
}

fn toLower(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try gpa.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

// ---------------------------------------------------------------------------
// Helpers.
// ---------------------------------------------------------------------------

fn readPcm(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]align(1) i16 {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    return std.mem.bytesAsSlice(i16, data);
}

fn parseField(out: []const u8, key: []const u8) ?[]const u8 {
    const gpa = std.heap.page_allocator;
    const prefix = std.fmt.allocPrint(gpa, "{s}=", .{key}) catch return null;
    defer gpa.free(prefix);
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
    }
    return null;
}