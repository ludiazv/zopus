//! zopus tests for the current build configuration.
//!
//! - T1: unit test of the X1 SIMD level selection.
//! - T2: encode/decode round trip of the canonical signal.
//! - T4: invalid input returns errors without crashing (bad sample rate,
//!       bad channel count, disallowed frame size, undersized decode
//!       buffer, non-multiple-of-channels pcm, corrupt packet, and
//!       empty packet → BadArg).
//! - T6: determinism of encode and decode.
//! - T9: version-pinned round trip through a packet file (golden hashes;
//!       golden assertions run only in the default host configuration).
//! - T10: 96 kHz is rejected while ENABLE_QEXT is off (1.6.1 gate).
//! - T11: the 1.6.1 QEXT/OSCE-BWE encoder CTLs are compiled out
//!       (OPUS_UNIMPLEMENTED) in this build.
//! - M6.5b: encoding into a 1-byte buffer yields a 1-byte truncated
//!       packet (libopus truncation semantics, pinned).
//!
//! T7/T8 (cross-build tolerance and quality) run in the cross-check step
//! (tests/cross_runner.zig), because they compare multiple builds.

const std = @import("std");
const opus = @import("opus");
const c = @import("opus_c");
const signal = @import("signal.zig");
const sources = @import("sources");
const test_config = @import("test_config");

const linux_os = std.Target.Os{ .tag = .linux, .version_range = .{ .none = {} } };

/// T2: maximum allowed absolute sample difference between the input and the
/// decoded output (after skipping the decoder lookahead), in int16 units,
/// and the minimum allowed signal-to-noise ratio in dB.
///
/// History: the first threshold (1000) was a pre-measurement guess and
/// failed (measured 3075); the next (8000) was an over-correction. 32 kbps
/// is well below lossless for a 440 Hz tone, so codec distortion is
/// expected: 3075/32768 is ~9.4% of full scale, with SNR 20.87 dB. The
/// final threshold is the measured value plus ~30% headroom (4000); the
/// SNR floor (15.0 dB vs measured 20.87) is the quality backstop. See
/// README.md and doc/REPORT.md §7.
const T2_MAX_DIFF: u32 = 4000;
const T2_MIN_SNR_DB: f64 = 15.0;

// ---------------------------------------------------------------------------
// T1: X1 level selection.
// ---------------------------------------------------------------------------

test "T1: x86 level selection" {
    const x86 = std.Target.Cpu.Arch.x86_64;
    const base = std.Target.Cpu.baseline(x86, linux_os);
    try std.testing.expect(sources.selectX86Level(base) == .sse2);

    const v2 = std.Target.Cpu.Model.toCpu(&std.Target.x86.cpu.x86_64_v2, x86);
    try std.testing.expect(sources.selectX86Level(v2) == .sse4_1);

    const v3 = std.Target.Cpu.Model.toCpu(&std.Target.x86.cpu.x86_64_v3, x86);
    try std.testing.expect(sources.selectX86Level(v3) == .avx2);

    // X4: v4 falls back to the avx2 level (v4 includes AVX2 and FMA).
    const v4 = std.Target.Cpu.Model.toCpu(&std.Target.x86.cpu.x86_64_v4, x86);
    try std.testing.expect(sources.selectX86Level(v4) == .avx2);
}

test "T1: overall level selection" {
    const x86 = std.Target.Cpu.Arch.x86_64;
    const linux = std.Target{
        .cpu = std.Target.Cpu.baseline(x86, linux_os),
        .os = linux_os,
        .abi = .gnu,
        .ofmt = .elf,
    };
    try std.testing.expect(sources.selectLevel(linux, true) == .x86_sse2);
    // B10: -Dsimd=off builds no SIMD group.
    try std.testing.expect(sources.selectLevel(linux, false) == .none);

    const aarch64 = std.Target{
        .cpu = std.Target.Cpu.baseline(.aarch64, linux_os),
        .os = linux_os,
        .abi = .gnu,
        .ofmt = .elf,
    };
    try std.testing.expect(sources.selectLevel(aarch64, true) == .aarch64_neon);
    try std.testing.expect(sources.selectLevel(aarch64, false) == .none);
}

test "T1: DRED extension disabled" {
    // The opus_dred_* API stubs are always present in libopus 1.6.1,
    // but with ENABLE_DRED undefined they must be no-ops: alloc returns
    // NULL and get_size() returns 0.
    try std.testing.expect(opus.dredDisabled());
}

// ---------------------------------------------------------------------------
// T2: round trip.
// ---------------------------------------------------------------------------

fn freePackets(gpa: std.mem.Allocator, packets: *std.ArrayList([]const u8)) void {
    for (packets.items) |p| gpa.free(p);
    packets.deinit(gpa);
}

fn roundTrip(gpa: std.mem.Allocator) !struct {
    packets: [][]const u8,
    decoded: []i16,
    lookahead: c_int,
} {
    const pcm_in = try signal.generateSignal(gpa);
    defer gpa.free(pcm_in);

    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();
    try enc.setBitrate(signal.BITRATE);

    var packets = std.ArrayList([]const u8).empty;
    errdefer freePackets(gpa, &packets);
    {
        const out_buf = try gpa.alloc(u8, signal.MAX_PACKET);
        errdefer gpa.free(out_buf);
        for (0..signal.N_FRAMES) |frame| {
            const start = frame * signal.FRAME_SAMPLES * signal.CHANNELS;
            const packet = try enc.encode(pcm_in[start .. start + signal.FRAME_SAMPLES * signal.CHANNELS], out_buf);
            try packets.append(gpa, try gpa.dupe(u8, packet));
        }
        gpa.free(out_buf);
    }

    var dec = try opus.Decoder.init(signal.SAMPLE_RATE, signal.CHANNELS);
    defer dec.deinit();
    // OPUS_GET_LOOKAHEAD is an encoder CTL in libopus 1.6.1.
    const lookahead = try enc.getLookahead();

    const decoded = try gpa.alloc(i16, signal.N_FRAMES * signal.FRAME_SAMPLES * signal.CHANNELS);
    errdefer freePackets(gpa, &packets);
    var total: usize = 0;
    for (packets.items) |packet| {
        const n = try dec.decode(packet, decoded[total * signal.CHANNELS ..]);
        total += n;
    }
    try std.testing.expectEqual(@as(usize, signal.SAMPLE_RATE) * signal.N_SECONDS, total);

    return .{ .packets = try packets.toOwnedSlice(gpa), .decoded = decoded, .lookahead = lookahead };
}

test "T2: round trip" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);

    const r = try roundTrip(gpa.allocator());
    defer {
        for (r.packets) |p| gpa.allocator().free(p);
        gpa.allocator().free(r.packets);
        gpa.allocator().free(r.decoded);
    }

    const pcm_in = try signal.generateSignal(gpa.allocator());
    defer gpa.allocator().free(pcm_in);

    // Frame and sample counts match.
    try std.testing.expectEqual(@as(usize, signal.N_FRAMES), r.packets.len);
    try std.testing.expect(r.decoded.len >= signal.N_FRAMES * signal.FRAME_SAMPLES * signal.CHANNELS);

    // After skipping the lookahead, the signal stays within tolerance.
    // Both channels are compared (a channel-inversion or single-channel
    // bug must not pass).
    const la = @as(usize, @intCast(r.lookahead));
    try std.testing.expect(r.decoded.len >= la * signal.CHANNELS);
    const n_overlap = @min(
        @as(usize, signal.SAMPLE_RATE) * signal.N_SECONDS,
        r.decoded.len / signal.CHANNELS - la,
    );
    // The decoded output is allowed to differ from the input by codec
    // distortion (32 kbps is well below lossless for a 440 Hz tone). We
    // bound both the worst-case sample error and the overall SNR.
    var max_diff: u32 = 0;
    var ss: f64 = 0;
    var se: f64 = 0;
    for (0..signal.CHANNELS) |ch| {
        for (0..n_overlap) |i| {
            const in_s = pcm_in[i * signal.CHANNELS + ch];
            const out_s = r.decoded[(la + i) * signal.CHANNELS + ch];
            const a = @as(f64, @floatFromInt(in_s));
            const b = @as(f64, @floatFromInt(out_s));
            const d = a - b;
            ss += a * a;
            se += d * d;
            const ad = @as(u32, @intCast(@abs(@as(i32, @intCast(in_s)) - @as(i32, @intCast(out_s)))));
            if (ad > max_diff) max_diff = ad;
        }
    }
    const snr = 10 * std.math.log10(ss / se);
    // No stdout diagnostics from tests (they trigger a cosmetic
    // "failed command" block in the 0.17 build summary); the measured
    // values are reported only on failure, and recorded in README.md /
    // doc/REPORT.md §7.
    if (max_diff > T2_MAX_DIFF or snr < T2_MIN_SNR_DB) {
        std.debug.panic("T2: lookahead={d} max_diff={d} (threshold {d}) snr={d:.2} dB (min {d:.1} dB)", .{ r.lookahead, max_diff, T2_MAX_DIFF, snr, T2_MIN_SNR_DB });
    }
}

// ---------------------------------------------------------------------------
// T4: invalid input.
// ---------------------------------------------------------------------------

test "T4: invalid sample rate" {
    var enc = opus.Encoder.init(44_100, 2, .audio) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    enc.deinit();
    unreachable;
}

test "T4: invalid channel count" {
    var enc = opus.Encoder.init(48_000, 3, .audio) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    enc.deinit();
    unreachable;
}

test "T4: disallowed frame size" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var enc = try opus.Encoder.init(48_000, 2, .audio);
    defer enc.deinit();

    // 959 samples per channel is not a valid Opus frame size.
    const bad = try gpa.allocator().alloc(i16, 959 * 2);
    defer gpa.allocator().free(bad);
    @memset(bad, 0);
    const out = try gpa.allocator().alloc(u8, signal.MAX_PACKET);
    defer gpa.allocator().free(out);
    const res = enc.encode(bad, out) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    _ = res;
    unreachable;
}

test "T4: decode into too-small buffer" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var dec = try opus.Decoder.init(48_000, 2);
    defer dec.deinit();

    // Encode one valid frame, then decode it into a buffer that holds fewer
    // samples than the frame.
    var enc = try opus.Encoder.init(48_000, 2, .audio);
    defer enc.deinit();
    const pcm = try gpa.allocator().alloc(i16, signal.FRAME_SAMPLES * 2);
    defer gpa.allocator().free(pcm);
    @memset(pcm, 100);
    const out = try gpa.allocator().alloc(u8, signal.MAX_PACKET);
    defer gpa.allocator().free(out);
    const packet = try enc.encode(pcm, out);

    const small = try gpa.allocator().alloc(i16, 4);
    defer gpa.allocator().free(small);
    const res = dec.decode(packet, small) catch |err| {
        try std.testing.expect(err == opus.Error.BufferTooSmall);
        return;
    };
    _ = res;
    unreachable;
}

test "T4: pcm length not a multiple of channels" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var enc = try opus.Encoder.init(48_000, 2, .audio);
    defer enc.deinit();

    // 961 samples for 2 channels is not a whole number of frames per
    // channel; the wrapper must reject it before calling C.
    const bad = try gpa.allocator().alloc(i16, 961);
    defer gpa.allocator().free(bad);
    @memset(bad, 0);
    const out = try gpa.allocator().alloc(u8, signal.MAX_PACKET);
    defer gpa.allocator().free(out);
    const res = enc.encode(bad, out) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    _ = res;
    unreachable;
}

test "T4: corrupt packet" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var dec = try opus.Decoder.init(48_000, 2);
    defer dec.deinit();

    // 50 bytes of 0xFF: invalid TOC/payload -> OPUS_INVALID_PACKET.
    var garbage: [50]u8 = undefined;
    @memset(&garbage, 0xFF);
    const pcm = try gpa.allocator().alloc(i16, signal.FRAME_SAMPLES * 2);
    defer gpa.allocator().free(pcm);
    const res = dec.decode(&garbage, pcm) catch |err| {
        try std.testing.expect(err == opus.Error.InvalidPacket);
        return;
    };
    _ = res;
    unreachable;
}

test "T4: empty packet is BadArg, conceal is explicit" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var dec = try opus.Decoder.init(48_000, 2);
    defer dec.deinit();

    // An empty packet is no longer silently packet-loss concealment:
    // it is a caller error. Loss is signalled only via conceal().
    const pcm = try gpa.allocator().alloc(i16, signal.FRAME_SAMPLES * 2);
    defer gpa.allocator().free(pcm);
    try std.testing.expectError(opus.Error.BadArg, dec.decode(&[_]u8{}, pcm));
    // conceal() writes a full 20 ms frame for a lost packet.
    const n = try dec.conceal(pcm);
    try std.testing.expectEqual(@as(usize, signal.FRAME_SAMPLES), n);
    // 100 samples is not a multiple of 2.5 ms (120 at 48 kHz): PLC
    // requires the 2.5 ms multiple, so the wrapper rejects it.
    const bad = try gpa.allocator().alloc(i16, 100 * 2);
    defer gpa.allocator().free(bad);
    try std.testing.expectError(opus.Error.BadArg, dec.conceal(bad));
}

// ---------------------------------------------------------------------------
// T6: determinism.
// ---------------------------------------------------------------------------

test "T6: determinism" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);

    const pcm_in = try signal.generateSignal(gpa.allocator());
    defer gpa.allocator().free(pcm_in);

    var h1: u64 = 0;
    var h2: u64 = 0;
    var d1: u64 = 0;
    var d2: u64 = 0;

    for (0..2) |pass| {
        var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
        defer enc.deinit();
        try enc.setBitrate(signal.BITRATE);
        const out_buf = try gpa.allocator().alloc(u8, signal.MAX_PACKET);
        defer gpa.allocator().free(out_buf);

        var packets = std.ArrayList([]const u8).empty;
        defer {
            for (packets.items) |p| gpa.allocator().free(p);
            packets.deinit(gpa.allocator());
        }
        for (0..signal.N_FRAMES) |frame| {
            const start = frame * signal.FRAME_SAMPLES * signal.CHANNELS;
            const packet = try enc.encode(pcm_in[start .. start + signal.FRAME_SAMPLES * signal.CHANNELS], out_buf);
            try packets.append(gpa.allocator(), try gpa.allocator().dupe(u8, packet));
        }
        const h = signal.encodeHash(packets.items);
        if (pass == 0) h1 = h else h2 = h;

        var dec = try opus.Decoder.init(signal.SAMPLE_RATE, signal.CHANNELS);
        defer dec.deinit();
        const decoded = try gpa.allocator().alloc(i16, signal.N_FRAMES * signal.FRAME_SAMPLES * signal.CHANNELS);
        defer gpa.allocator().free(decoded);
        var total: usize = 0;
        for (packets.items) |packet| {
            total += try dec.decode(packet, decoded[total * signal.CHANNELS ..]);
        }
        try std.testing.expectEqual(@as(usize, signal.SAMPLE_RATE) * signal.N_SECONDS, total);
        const dh = signal.pcmHash(decoded);
        if (pass == 0) d1 = dh else d2 = dh;
    }

    try std.testing.expectEqual(h1, h2);
    try std.testing.expectEqual(d1, d2);
}

// ---------------------------------------------------------------------------
// T9: version-pinned round trip (M6.3).
// ---------------------------------------------------------------------------

// Golden hashes for the canonical signal with libopus 1.6.1 in the default
// host configuration (x86_64 baseline, SIMD on, Debug). PCM is NOT
// bit-stable across libopus versions - the 1.5.2 values were
// 91cd580bbcb73068 / a6a83aba6d2e4378 (doc/BASELINE-1.5.2.md) - so these
// hashes pin the vendored version and this build configuration: swapping
// the tree or the config without updating the docs fails this test
// loudly. test_config.check_golden_hashes (set by build.zig) is true only
// for that configuration; other configurations (v2/v3/v4, -Dsimd=off,
// ReleaseFast) run the same round trip in memory without the golden
// assertions and without the file I/O (so parallel cross-check test
// steps cannot race on a shared temp dir).
const T9_GOLDEN_ENC_HASH: u64 = 0x3a30938d9da32aec;
const T9_GOLDEN_DEC_HASH: u64 = 0x532ffee0a473b88f;

test "T9: version-pinned round trip" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();

    // 1. Encode the canonical signal in memory; hash the packets.
    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();
    try enc.setBitrate(signal.BITRATE);
    const pcm_in = try signal.generateSignal(alloc);
    defer alloc.free(pcm_in);

    var packets = std.ArrayList([]const u8).empty;
    defer {
        for (packets.items) |p| alloc.free(p);
        packets.deinit(alloc);
    }
    {
        const out_buf = try alloc.alloc(u8, signal.MAX_PACKET);
        defer alloc.free(out_buf);
        for (0..signal.N_FRAMES) |frame| {
            const start = frame * signal.FRAME_SAMPLES * signal.CHANNELS;
            const packet = try enc.encode(pcm_in[start .. start + signal.FRAME_SAMPLES * signal.CHANNELS], out_buf);
            try packets.append(alloc, try alloc.dupe(u8, packet));
        }
    }
    const enc_hash = signal.encodeHash(packets.items);

    // 2. Decode the packets with a fresh decoder.
    var dec = try opus.Decoder.init(signal.SAMPLE_RATE, signal.CHANNELS);
    defer dec.deinit();
    const decoded = try alloc.alloc(i16, signal.N_FRAMES * signal.FRAME_SAMPLES * signal.CHANNELS);
    defer alloc.free(decoded);
    var total: usize = 0;

    if (test_config.check_golden_hashes) {
        // Golden configuration: round trip through a packet file (u32 LE
        // length + bytes, the cross-check harness format) and assert the
        // version-pinned hashes.
        var io_t = std.Io.Threaded.init(alloc, .{});
        defer std.Io.Threaded.deinit(&io_t);
        const io = std.Io.Threaded.io(&io_t);

        const cwd = std.Io.Dir.cwd();
        const tmp = "zopus_t9_tmp";
        cwd.createDir(io, tmp, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        defer cwd.deleteTree(io, tmp) catch {};

        const pkt_path = std.Io.Dir.path.join(alloc, &.{ tmp, "t9.pkt" }) catch unreachable;
        defer alloc.free(pkt_path);
        {
            var file = try cwd.createFile(io, pkt_path, .{});
            defer file.close(io);
            for (packets.items) |packet| {
                const len = std.mem.nativeToLittle(u32, @intCast(packet.len));
                try file.writeStreamingAll(io, std.mem.asBytes(&len));
                try file.writeStreamingAll(io, packet);
            }
        }

        const data = try cwd.readFileAlloc(io, pkt_path, alloc, .unlimited);
        defer alloc.free(data);
        var pos: usize = 0;
        while (pos + 4 <= data.len) {
            const len = @as(u32, data[pos]) |
                (@as(u32, data[pos + 1]) << 8) |
                (@as(u32, data[pos + 2]) << 16) |
                (@as(u32, data[pos + 3]) << 24);
            pos += 4;
            if (pos + len > data.len) return error.BadPacketFile;
            total += try dec.decode(data[pos .. pos + len], decoded[total * signal.CHANNELS ..]);
            pos += len;
        }

        try std.testing.expectEqual(@as(usize, signal.SAMPLE_RATE) * signal.N_SECONDS, total);
        const dec_hash = signal.pcmHash(decoded);
        if (enc_hash != T9_GOLDEN_ENC_HASH or dec_hash != T9_GOLDEN_DEC_HASH) {
            std.debug.panic("T9: enc_hash={x} (golden {x}) dec_hash={x} (golden {x})", .{
                enc_hash, T9_GOLDEN_ENC_HASH, dec_hash, T9_GOLDEN_DEC_HASH,
            });
        }
    } else {
        // Non-golden configuration: in-memory decode, sample-count check.
        for (packets.items) |packet| {
            total += try dec.decode(packet, decoded[total * signal.CHANNELS ..]);
        }
        try std.testing.expectEqual(@as(usize, signal.SAMPLE_RATE) * signal.N_SECONDS, total);
    }
}

// ---------------------------------------------------------------------------
// T10: 96 kHz gate (M6.4).
// ---------------------------------------------------------------------------

test "T10: 96 kHz rejected by encoder while QEXT is off" {
    // 1.6.1 accepts 96 kHz only when ENABLE_QEXT is defined (W3 / M3.1);
    // this build leaves it undefined, so the wrapper must reject 96000
    // with BadArg. If QEXT is ever enabled, this test must be updated
    // (and SampleRates extended) deliberately.
    var enc = opus.Encoder.init(96_000, 2, .audio) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    enc.deinit();
    unreachable;
}

test "T10: 96 kHz rejected by decoder while QEXT is off" {
    var dec = opus.Decoder.init(96_000, 2) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    dec.deinit();
    unreachable;
}

// ---------------------------------------------------------------------------
// T11: 1.6.1 CTLs compiled out (M6.5).
// ---------------------------------------------------------------------------

test "T11: QEXT and OSCE-BWE CTLs are OPUS_UNIMPLEMENTED" {
    // The CTL request codes exist in the 1.6.1 header (and therefore in
    // the generated opus_c module), but with ENABLE_QEXT and
    // ENABLE_OSCE_BWE undefined the library must answer
    // OPUS_UNIMPLEMENTED (M3.1). This pins the compiled-out state.
    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();

    const qext = c.opus_encoder_ctl(enc.handle, c.OPUS_SET_QEXT_REQUEST, @as(c_int, 1));
    try std.testing.expectEqual(@as(c_int, c.OPUS_UNIMPLEMENTED), qext);

    const osce = c.opus_encoder_ctl(enc.handle, c.OPUS_SET_OSCE_BWE_REQUEST, @as(c_int, 1));
    try std.testing.expectEqual(@as(c_int, c.OPUS_UNIMPLEMENTED), osce);
}

// ---------------------------------------------------------------------------
// M6.5b: 1-byte out buffer truncation.
// ---------------------------------------------------------------------------

test "M6.5b: 1-byte out buffer yields a 1-byte packet" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();

    const pcm = try gpa.allocator().alloc(i16, signal.FRAME_SAMPLES * signal.CHANNELS);
    defer gpa.allocator().free(pcm);
    @memset(pcm, 100);

    // libopus truncates the output to the requested size instead of
    // failing: a 1-byte buffer yields a 1-byte (truncated) packet.
    var out: [1]u8 = undefined;
    const packet = try enc.encode(pcm, &out);
    try std.testing.expectEqual(@as(usize, 1), packet.len);
}

// ---------------------------------------------------------------------------
// Stage 1: per-rate frame sizes, f32, CTLs, packetSamples, reset.
// ---------------------------------------------------------------------------

const durations = [_]opus.FrameDuration{ .ms2_5, .ms5, .ms10, .ms20, .ms40, .ms60, .ms80, .ms100, .ms120 };

fn fillSineI16(alloc: std.mem.Allocator, rate: u32, channels: u8, frame_samples: usize) ![]i16 {
    const pcm = try alloc.alloc(i16, frame_samples * channels);
    const inc = 2.0 * std.math.pi * 440.0 / @as(f64, @floatFromInt(rate));
    for (0..frame_samples) |i| {
        const v = @as(i16, @intCast(@as(i32, @intFromFloat(@round(0.3 * 32767.0 * @sin(inc * @as(f64, @floatFromInt(i))))))));
        for (0..channels) |ch| pcm[i * channels + ch] = v;
    }
    return pcm;
}

fn fillSineF32(alloc: std.mem.Allocator, rate: u32, channels: u8, frame_samples: usize) ![]f32 {
    const pcm = try alloc.alloc(f32, frame_samples * channels);
    const inc = 2.0 * std.math.pi * 440.0 / @as(f64, @floatFromInt(rate));
    for (0..frame_samples) |i| {
        const v: f32 = @floatCast(0.3 * @sin(inc * @as(f64, @floatFromInt(i))));
        for (0..channels) |ch| pcm[i * channels + ch] = v;
    }
    return pcm;
}

test "stage1: 20 ms round trip at all rates, mono/stereo, i16 and f32" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    for (opus.SampleRates) |rate| {
        for ([_]u8{ 1, 2 }) |channels| {
            const frame = rate / 50; // 20 ms
            var enc = try opus.Encoder.init(rate, channels, .audio);
            defer enc.deinit();
            var dec = try opus.Decoder.init(rate, channels);
            defer dec.deinit();

            // i16
            const pin = try fillSineI16(alloc, rate, channels, frame);
            defer alloc.free(pin);
            const pkt = try enc.encode(pin, out_buf);
            try std.testing.expectEqual(@as(u32, @intCast(frame)), try opus.packetSamples(pkt, rate));
            const pout = try alloc.alloc(i16, frame * channels);
            defer alloc.free(pout);
            try std.testing.expectEqual(frame, try dec.decode(pkt, pout));

            // f32
            const pfin = try fillSineF32(alloc, rate, channels, frame);
            defer alloc.free(pfin);
            const pktf = try enc.encodeFloat(pfin, out_buf);
            const pfout = try alloc.alloc(f32, frame * channels);
            defer alloc.free(pfout);
            try std.testing.expectEqual(frame, try dec.decodeFloat(pktf, pfout));
            try std.testing.expect(std.math.isFinite(pfout[0]));
        }
    }
}

test "stage1: all durations at all rates round trip and report their length" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    for (opus.SampleRates) |rate| {
        for (durations) |dur| {
            const frame = dur.frameSamples(rate).?;
            var enc = try opus.Encoder.init(rate, 2, .audio);
            defer enc.deinit();
            var dec = try opus.Decoder.init(rate, 2);
            defer dec.deinit();
            const pin = try fillSineI16(alloc, rate, 2, frame);
            defer alloc.free(pin);
            const pkt = try enc.encode(pin, out_buf);
            try std.testing.expectEqual(@as(u32, @intCast(frame)), try opus.packetSamples(pkt, rate));
            // 48 kHz view of the same packet must scale by 48000/rate.
            try std.testing.expectEqual(@as(u32, @intCast(frame * (48_000 / rate))), try opus.packetSamples(pkt, 48_000));
            const pout = try alloc.alloc(i16, frame * 2);
            defer alloc.free(pout);
            try std.testing.expectEqual(frame, try dec.decode(pkt, pout));
        }
    }
    // Unsupported rate and a non-duration frame size are rejected.
    try std.testing.expect(opus.FrameDuration.ms20.frameSamples(44_100) == null);
    var enc = try opus.Encoder.init(16_000, 1, .audio);
    defer enc.deinit();
    const bad = try alloc.alloc(i16, 959);
    defer alloc.free(bad);
    @memset(bad, 0);
    const res = enc.encode(bad, out_buf) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    _ = res;
    unreachable;
}

test "stage1: setters work between frames" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    var enc = try opus.Encoder.init(16_000, 1, .voip);
    defer enc.deinit();
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    const frame = try fillSineI16(alloc, 16_000, 1, 320);
    defer alloc.free(frame);
    _ = try enc.encode(frame, out_buf);

    try enc.setBitrate(24_000);
    try enc.setComplexity(4);
    try enc.setDtx(true);
    try enc.setVbr(true);
    try enc.setVbrConstraint(true);
    _ = try enc.encode(frame, out_buf);

    try std.testing.expectEqual(@as(i32, 4), try enc.getComplexity());
    try std.testing.expect(try enc.getDtx());
    try std.testing.expect(try enc.getVbr());
    try std.testing.expect(try enc.getVbrConstraint());

    try enc.setComplexity(10);
    try enc.setDtx(false);
    try enc.setVbr(false);
    try std.testing.expectEqual(@as(i32, 10), try enc.getComplexity());
    try std.testing.expect(!(try enc.getDtx()));
    try std.testing.expect(!(try enc.getVbr()));
    _ = try enc.encode(frame, out_buf);

    const bad = enc.setComplexity(11) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    _ = bad;
    unreachable;
}

test "stage1: DTX silence collapses to 1-2 byte packets" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    var enc = try opus.Encoder.init(16_000, 1, .voip);
    defer enc.deinit();
    try enc.setBitrate(24_000);
    try enc.setComplexity(10);
    try enc.setDtx(true);
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    const silence = try alloc.alloc(i16, 320);
    defer alloc.free(silence);
    @memset(silence, 0);
    var min_len: usize = opus.max_packet_bytes;
    var tiny: [2]u8 = undefined;
    var tiny_len: usize = 0;
    for (0..60) |_| {
        const pkt = try enc.encode(silence, out_buf);
        min_len = @min(min_len, pkt.len);
        if (pkt.len <= 2 and tiny_len == 0) {
            @memcpy(tiny[0..pkt.len], pkt);
            tiny_len = pkt.len;
        }
    }
    try std.testing.expect(tiny_len > 0 and tiny_len <= 2);
    try std.testing.expectEqual(min_len, tiny_len);
    // A DTX (tiny) packet is still an ordinary packet: 20 ms long
    // and decodable.
    var dec = try opus.Decoder.init(16_000, 1);
    defer dec.deinit();
    try std.testing.expectEqual(@as(u32, 320), try opus.packetSamples(tiny[0..tiny_len], 16_000));
    const pout = try alloc.alloc(i16, 320);
    defer alloc.free(pout);
    try std.testing.expectEqual(@as(usize, 320), try dec.decode(tiny[0..tiny_len], pout));
}

test "stage1: reset keeps bitrate, complexity and DTX" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    var enc = try opus.Encoder.init(48_000, 1, .voip);
    defer enc.deinit();
    try enc.setBitrate(32_000);
    try enc.setComplexity(3);
    try enc.setDtx(true);
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    const frame = try fillSineI16(alloc, 48_000, 1, 960);
    defer alloc.free(frame);
    _ = try enc.encode(frame, out_buf);
    try enc.reset();
    try std.testing.expectEqual(@as(i32, 3), try enc.getComplexity());
    try std.testing.expect(try enc.getDtx());
    _ = try enc.encode(frame, out_buf);

    var dec = try opus.Decoder.init(48_000, 1);
    defer dec.deinit();
    const pout = try alloc.alloc(i16, 960);
    defer alloc.free(pout);
    try dec.reset();
    try std.testing.expectEqual(@as(usize, 960), try dec.conceal(pout));
    try dec.setGain(256);
    try std.testing.expectEqual(@as(i16, 256), try dec.getGain());
}

test "stage1: preSkip48k scales lookahead, trailingSilence flushes" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    var enc16 = try opus.Encoder.init(16_000, 1, .audio);
    defer enc16.deinit();
    const la16 = try enc16.getLookahead();
    try std.testing.expectEqual(@as(u32, @intCast(la16 * 3)), try enc16.preSkip48k());
    var enc48 = try opus.Encoder.init(48_000, 1, .audio);
    defer enc48.deinit();
    try std.testing.expectEqual(@as(u32, @intCast(try enc48.getLookahead())), try enc48.preSkip48k());
    // Empty input: one full frame of silence pushes the lookahead out.
    try std.testing.expectEqual(@as(usize, 960), try enc48.trailingSilence(960, 0));
    // Input exactly on a frame boundary still needs one full extra
    // frame to push the lookahead out.
    try std.testing.expectEqual(@as(usize, 960), try enc48.trailingSilence(960, 960));
    // Any input: input + silence must land on a whole frame, and the
    // silence must be less than one extra frame beyond the input.
    const input: usize = 1000;
    const sil = try enc48.trailingSilence(960, input);
    try std.testing.expectEqual(@as(usize, 0), (input + sil) % 960);
    try std.testing.expect(sil < 960 + @as(usize, @intCast(try enc48.getLookahead())));
    const bad = enc48.trailingSilence(959, input) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    _ = bad;
    unreachable;
}

test "stage1: conceal f32, version string, packetSamples errors" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    var dec = try opus.Decoder.init(48_000, 2);
    defer dec.deinit();
    const pcm = try alloc.alloc(f32, 960 * 2);
    defer alloc.free(pcm);
    try std.testing.expectEqual(@as(usize, 960), try dec.concealFloat(pcm));
    try std.testing.expect(std.mem.indexOf(u8, opus.versionString(), "1.6.1") != null);
    const bad = opus.packetSamples(&[_]u8{}, 48_000) catch |err| {
        try std.testing.expect(err == opus.Error.BadArg);
        return;
    };
    _ = bad;
    unreachable;
}
