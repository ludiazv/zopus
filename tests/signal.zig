//! Canonical test signal shared by the Zig tests, the cross-build harness,
//! and (by identical integer/float formula) the C example c/main.c.
//!
//! 1 second of a 440 Hz stereo sine at 48 kHz, amplitude 10000, encoded in
//! 20 ms frames. The sine is computed as 10000 * sin(inc * i) with inc =
//! 2*pi*440/48000 and rounded to i16; both Zig (@sin, lowered to the
//! system libm for f64 on Linux) and C (libm sin + lround) produce
//! identical samples.

const std = @import("std");

pub const SAMPLE_RATE: u32 = 48_000;
pub const CHANNELS: u8 = 2;
pub const N_SECONDS: u32 = 1;
pub const FRAME_SAMPLES: usize = 960; // 20 ms at 48 kHz
pub const N_FRAMES: usize = (SAMPLE_RATE * @as(usize, N_SECONDS)) / FRAME_SAMPLES;
pub const BITRATE: i32 = 32_000;
pub const MAX_PACKET: usize = 8192;

pub const FNV_OFFSET: u64 = 0xcbf29ce484222325;
pub const FNV_PRIME: u64 = 0x100000001b3;

pub fn fnv1aUpdate(h: u64, data: []const u8) u64 {
    var out = h;
    for (data) |byte| {
        out ^= byte;
        // FNV-1a is defined over modulo 2^64 arithmetic.
        out = @mulWithOverflow(out, FNV_PRIME)[0];
    }
    return out;
}

/// Allocates and fills the canonical interleaved signal.
pub fn generateSignal(allocator: std.mem.Allocator) ![]i16 {
    const n = @as(usize, SAMPLE_RATE) * N_SECONDS;
    const pcm = try allocator.alloc(i16, n * CHANNELS);
    const inc = 2.0 * std.math.pi * 440.0 / @as(f64, SAMPLE_RATE);
    for (0..n) |i| {
        const s = @as(i16, @intCast(@as(i32, @intFromFloat(@round(10000.0 * @sin(inc * @as(f64, @floatFromInt(i))))))));
        pcm[i * CHANNELS] = s;
        pcm[i * CHANNELS + 1] = s;
    }
    return pcm;
}

/// Folds the encoded packets (4-byte big-endian length + bytes, per frame)
/// into an FNV-1a hash.
pub fn encodeHash(packets: []const []const u8) u64 {
    var h = FNV_OFFSET;
    for (packets) |packet| {
        const len = @as(u32, @intCast(packet.len));
        const size_be: [4]u8 = .{
            @intCast(len >> 24),
            @intCast(len >> 16),
            @intCast(len >> 8),
            @intCast(len),
        };
        h = fnv1aUpdate(h, &size_be);
        h = fnv1aUpdate(h, packet);
    }
    return h;
}

pub fn pcmHash(pcm: []const i16) u64 {
    return fnv1aUpdate(FNV_OFFSET, std.mem.sliceAsBytes(pcm));
}