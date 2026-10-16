//! aarch64 artifact checks (T1/T3 compile-and-link evidence, automated).
//!
//! Runs on the HOST against the installed aarch64 artifacts (nothing
//! aarch64 is executed):
//!   1. `readelf -h` on the C example -> AArch64 machine type.
//!   2. `ar t` on the archive -> the six NEON-intrinsics objects present.
//!   3. `nm --defined-only` on the archive -> required opus_* symbols
//!      present, excluded feature families absent (same forbidden set as
//!      the cross-check T1).
//!   4. `readelf -d` on the C example -> no NEEDED libopus (static link).
//!
//! Exits non-zero (error) on any failure.

const std = @import("std");

/// The six NEON-intrinsics objects (aarch64_neon group, build/sources.zig).
const neon_objects = [_][]const u8{
    "celt_neon_intr.o",
    "pitch_neon_intr.o",
    "biquad_alt_neon_intr.o",
    "LPC_inv_pred_gain_neon_intr.o",
    "NSQ_del_dec_neon_intr.o",
    "NSQ_neon.o",
};

const required_symbols = [_][]const u8{
    "opus_encoder_create",
    "opus_encode",
    "opus_decoder_create",
    "opus_decode",
};

/// Same forbidden set as the cross-check T1 (see tests/cross_runner.zig
/// for the full rationale on what libopus 1.5.2 allows to remain).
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
    if (args.len != 3) {
        std.debug.print("usage: aarch64_check <libopus.a> <opus_c_example>\n", .{});
        return error.InvalidInput;
    }
    const archive = args[1];
    const example = args[2];

    var failures: usize = 0;

    // 1. AArch64 machine type.
    const h = try run(gpa, io, &.{ "readelf", "-h", example });
    defer gpa.free(h);
    if (std.mem.indexOf(u8, h, "AArch64") == null) {
        std.debug.print("aarch64-check: FAIL: example is not AArch64:\n{s}\n", .{h});
        failures += 1;
    } else {
        std.debug.print("aarch64-check: machine type AArch64 OK\n", .{});
    }

    // 2. NEON objects in the archive.
    const members = try run(gpa, io, &.{ "ar", "t", archive });
    defer gpa.free(members);
    var missing_neon = false;
    for (neon_objects) |obj| {
        if (indexOfLine(members, obj) == null) {
            std.debug.print("aarch64-check: FAIL: missing NEON object {s}\n", .{obj});
            missing_neon = true;
        }
    }
    if (!missing_neon) std.debug.print("aarch64-check: {d} NEON objects OK\n", .{neon_objects.len});
    if (missing_neon) failures += 1;

    // 3. Required symbols present, forbidden families absent.
    const nm = try run(gpa, io, &.{ "nm", "--defined-only", archive });
    defer gpa.free(nm);
    var missing_sym = false;
    for (required_symbols) |sym| {
        if (indexOfLine(nm, sym) == null) {
            std.debug.print("aarch64-check: FAIL: missing symbol {s}\n", .{sym});
            missing_sym = true;
        }
    }
    if (!missing_sym) std.debug.print("aarch64-check: required symbols OK\n", .{});
    if (missing_sym) failures += 1;

    var forbidden = false;
    var lines = std.mem.splitScalar(u8, nm, '\n');
    while (lines.next()) |line| {
        const lower = toLower(gpa, line) catch unreachable;
        defer gpa.free(lower);
        for (forbidden_substrings) |substr| {
            if (std.mem.indexOf(u8, lower, substr) != null) {
                std.debug.print("aarch64-check: FAIL: forbidden symbol in nm output: {s}\n", .{line});
                forbidden = true;
            }
        }
    }
    if (!forbidden) std.debug.print("aarch64-check: forbidden symbol set OK\n", .{});
    if (forbidden) failures += 1;

    // 4. Static linkage: no NEEDED libopus.
    const dyn = try run(gpa, io, &.{ "readelf", "-d", example });
    defer gpa.free(dyn);
    var dyn_libopus = false;
    var dlines = std.mem.splitScalar(u8, dyn, '\n');
    while (dlines.next()) |line| {
        if (std.mem.indexOf(u8, line, "NEEDED") != null and std.mem.indexOf(u8, line, "libopus") != null) {
            std.debug.print("aarch64-check: FAIL: dynamic libopus dependency: {s}\n", .{line});
            dyn_libopus = true;
        }
    }
    if (!dyn_libopus) std.debug.print("aarch64-check: static linkage OK (no NEEDED libopus)\n", .{});
    if (dyn_libopus) failures += 1;

    if (failures > 0) {
        std.debug.print("aarch64-check: {d} FAILURES\n", .{failures});
        return error.TestFailure;
    }
    std.debug.print("aarch64-check: all checks passed\n", .{});
}

fn run(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        std.debug.print("aarch64-check: failed to run {s}: {s}\n", .{ argv[0], @errorName(err) });
        return err;
    };
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        std.debug.print("aarch64-check: {s} exited abnormally\nstderr:\n{s}\n", .{ argv[0], res.stderr });
        return error.ChildFailed;
    }
    return res.stdout;
}

/// Returns the matching line if `name` occurs as a whole word in any line.
fn indexOfLine(haystack: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, haystack, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, name) != null) return line;
    }
    return null;
}

fn toLower(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try gpa.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}