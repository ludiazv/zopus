//! Cross-build harness (T3/T7/T8).
//!
//! One executable is built per x86_64 SIMD level and for the -Dsimd=off
//! reference build, each linking its own libopus. The cross-check runner
//! invokes the harnesses to encode/decode the canonical signal and compares
//! the results across builds.
//!
//! Modes:
//!   harness encode <pkt-file>         encode the canonical signal
//!   harness decode <pkt-file> <pcm>   decode a packet file to interleaved i16
//!   harness hashes                    encode+decode in memory, print hashes
//!
//! Packet file format: N_FRAMES frames, each a u32 little-endian length
//! followed by the packet bytes.

const std = @import("std");
const opus = @import("opus");
const signal = @import("signal.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(gpa);
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |arg| {
        try args.append(gpa, arg);
    }
    if (args.items.len < 2) {
        std.debug.print("usage: harness <encode|decode|hashes> [files...]\n", .{});
        return error.InvalidInput;
    }
    if (std.mem.eql(u8, args.items[1], "encode")) {
        try encodeMode(io, args.items);
    } else if (std.mem.eql(u8, args.items[1], "decode")) {
        try decodeMode(io, args.items);
    } else if (std.mem.eql(u8, args.items[1], "hashes")) {
        try hashesMode(io);
    } else {
        std.debug.print("unknown mode {s}\n", .{args.items[1]});
        return error.InvalidInput;
    }
}

fn encodeMode(io: std.Io, args: []const []const u8) !void {
    if (args.len != 3) return usage("encode <pkt-file>");
    const gpa = std.heap.page_allocator;

    const pcm_in = try signal.generateSignal(gpa);
    defer gpa.free(pcm_in);

    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();
    try enc.setBitrate(signal.BITRATE);

    const out_buf = try gpa.alloc(u8, signal.MAX_PACKET);
    defer gpa.free(out_buf);

    const cwd = std.Io.Dir.cwd();
    var file = try cwd.createFile(io, args[2], .{});
    defer file.close(io);
    for (0..signal.N_FRAMES) |frame| {
        const start = frame * signal.FRAME_SAMPLES * signal.CHANNELS;
        const packet = try enc.encode(pcm_in[start .. start + signal.FRAME_SAMPLES * signal.CHANNELS], out_buf);
        const len = std.mem.nativeToLittle(u32, @intCast(packet.len));
        try file.writeStreamingAll(io, std.mem.asBytes(&len));
        try file.writeStreamingAll(io, packet);
    }
}

/// Result fields go to stdout (machine-readable); diagnostics go to stderr.
fn printOut(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    try w.interface.print(fmt, args);
    try w.flush();
}

fn decodeMode(io: std.Io, args: []const []const u8) !void {
    if (args.len != 4) return usage("decode <pkt-file> <pcm-file>");
    const gpa = std.heap.page_allocator;
    const cwd = std.Io.Dir.cwd();

    const data = try cwd.readFileAlloc(io, args[2], gpa, .unlimited);
    defer gpa.free(data);

    var dec = try opus.Decoder.init(signal.SAMPLE_RATE, signal.CHANNELS);
    defer dec.deinit();

    const pcm = try gpa.alloc(i16, signal.N_FRAMES * signal.FRAME_SAMPLES * signal.CHANNELS);
    var total: usize = 0;
    var pos: usize = 0;
    while (pos + 4 <= data.len) {
        // Little-endian u32 length prefix.
        const len = @as(u32, data[pos]) |
            (@as(u32, data[pos + 1]) << 8) |
            (@as(u32, data[pos + 2]) << 16) |
            (@as(u32, data[pos + 3]) << 24);
        pos += 4;
        if (pos + len > data.len) return error.BadPacketFile;
        const n = try dec.decode(data[pos .. pos + len], pcm[total * signal.CHANNELS ..]);
        total += n;
        pos += len;
    }

    var file = try cwd.createFile(io, args[3], .{});
    defer file.close(io);
    try file.writeStreamingAll(io, std.mem.sliceAsBytes(pcm[0 .. total * signal.CHANNELS]));
    const lookahead = try queryLookahead();
    try printOut(io, "DECODED_SAMPLES={d}\n", .{total});
    try printOut(io, "LOOKAHEAD={d}\n", .{lookahead});
}

/// OPUS_GET_LOOKAHEAD is an encoder CTL in libopus 1.5.2; query it on a
/// throwaway encoder with the canonical configuration.
fn queryLookahead() !c_int {
    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();
    return enc.getLookahead();
}

fn hashesMode(io: std.Io) !void {
    const gpa = std.heap.page_allocator;

    const pcm_in = try signal.generateSignal(gpa);
    defer gpa.free(pcm_in);

    var enc = try opus.Encoder.init(signal.SAMPLE_RATE, signal.CHANNELS, .audio);
    defer enc.deinit();
    try enc.setBitrate(signal.BITRATE);

    var packets = std.ArrayList([]const u8).empty;
    defer {
        for (packets.items) |p| gpa.free(p);
        packets.deinit(gpa);
    }
    const out_buf = try gpa.alloc(u8, signal.MAX_PACKET);
    defer gpa.free(out_buf);
    for (0..signal.N_FRAMES) |frame| {
        const start = frame * signal.FRAME_SAMPLES * signal.CHANNELS;
        const packet = try enc.encode(pcm_in[start .. start + signal.FRAME_SAMPLES * signal.CHANNELS], out_buf);
        try packets.append(gpa, try gpa.dupe(u8, packet));
    }
    const enc_hash = signal.encodeHash(packets.items);

    var dec = try opus.Decoder.init(signal.SAMPLE_RATE, signal.CHANNELS);
    defer dec.deinit();
    const lookahead = try queryLookahead();
    const decoded = try gpa.alloc(i16, signal.N_FRAMES * signal.FRAME_SAMPLES * signal.CHANNELS);
    defer gpa.free(decoded);
    var total: usize = 0;
    for (packets.items) |packet| {
        total += try dec.decode(packet, decoded[total * signal.CHANNELS ..]);
    }
    const dec_hash = signal.pcmHash(decoded[0 .. total * signal.CHANNELS]);

    try printOut(io, "ENC_HASH={x}\n", .{enc_hash});
    try printOut(io, "DEC_HASH={x}\n", .{dec_hash});
    try printOut(io, "LOOKAHEAD={d}\n", .{lookahead});
    try printOut(io, "DECODED_SAMPLES={d}\n", .{total});
}

fn usage(comptime what: []const u8) error{InvalidInput} {
    std.debug.print("usage: harness " ++ what ++ "\n", .{});
    return error.InvalidInput;
}