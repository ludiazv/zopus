//! wavopus - a tiny WAV <-> Opus converter built on the zopus package.
//!
//! It exists to show, in one short program, how a consumer uses zopus:
//!   1. read interleaved 16-bit PCM,
//!   2. `opus.Encoder.init` + `setBitrate` + `encode` per 20 ms frame,
//!   3. `opus.Decoder.init` + `decode` per packet,
//!   4. write the PCM back out.
//!
//! Formats kept deliberately simple:
//!   * WAV: RIFF, 16-bit PCM, mono or stereo, any sample rate (the
//!     encoder always runs at 48 kHz, so other rates get a demo-grade
//!     linear resample on the way in).
//!   * Opus: raw length-prefixed packets - each packet stored as
//!     [u32 little-endian byte length][packet bytes]. This is not the
//!     Ogg container; it is just enough framing for the two files to
//!     round-trip. (A real product would write Ogg/Opus.)
//!
//! Usage:
//!   wavopus encode <in.wav> <out.opus> [-b kbps]
//!   wavopus decode <in.opus> <out.wav> [-r rate] [-c channels]

const std = @import("std");
const zopus = @import("zopus");
const opus = zopus.opus;

const ENC_RATE: u32 = 48_000; // the encoder always runs at 48 kHz
const FRAME_MS: u32 = 20; // 20 ms frames (960 samples/ch at 48 kHz)
const DEFAULT_BITRATE_KBPS = 32;
const DEFAULT_OUT_RATE: u32 = 48_000;
const DEFAULT_CHANNELS: u8 = 2;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(gpa);
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |arg| {
        try args.append(gpa, arg);
    }

    if (args.items.len < 2) return usage(io);
    if (std.mem.eql(u8, args.items[1], "encode")) {
        return encode(io, gpa, args.items[2..]);
    } else if (std.mem.eql(u8, args.items[1], "decode")) {
        return decode(io, gpa, args.items[2..]);
    } else if (std.mem.eql(u8, args.items[1], "help") or
        std.mem.eql(u8, args.items[1], "--help") or
        std.mem.eql(u8, args.items[1], "-h"))
    {
        return usage(io);
    } else {
        printErr(io, "wavopus: unknown command '{s}'\n", .{args.items[1]}) catch {};
        usage(io) catch {};
        std.process.exit(2);
    }
}

// ---------------------------------------------------------------------
// encode: wav -> opus
// ---------------------------------------------------------------------

fn encode(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) !void {
    var bitrate_kbps: u32 = DEFAULT_BITRATE_KBPS;
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-b") and i + 1 < args.len) {
            i += 1;
            bitrate_kbps = parseUint(u32, args[i]) catch return badUsage(io, "invalid -b value");
        } else if (in_path == null) {
            in_path = args[i];
        } else {
            out_path = args[i];
        }
    }
    if (in_path == null or out_path == null) return badUsage(io, "encode needs <in.wav> <out.opus>");
    if (bitrate_kbps < 1 or bitrate_kbps > 510)
        return badUsage(io, "bitrate must be 1..510 kbps");

    const wav = try readWav(io, gpa, in_path.?);
    defer gpa.free(wav.samples);

    // Resample to 48 kHz if the file is not already there.
    const resampled = if (wav.rate != ENC_RATE) blk: {
        try printErr(io, "wavopus: input is {d} Hz; linear-resampling to 48000 Hz (demo-grade)\n", .{wav.rate});
        break :blk try resampleLinear(gpa, wav.samples, wav.channels, wav.rate, ENC_RATE);
    } else null;
    const pcm: []const i16 = resampled orelse wav.samples;
    defer if (resampled) |r| gpa.free(r); // the resampled buffer is ours

    // --- the actual zopus usage, encode side ---
    var enc = try opus.Encoder.init(ENC_RATE, wav.channels, .audio);
    defer enc.deinit();
    try enc.setBitrate(@as(i32, @intCast(bitrate_kbps * 1000)));

    const frame: usize = ENC_RATE / 1000 * FRAME_MS * wav.channels; // 960 * ch
    const frame_buf = try gpa.alloc(i16, frame);
    defer gpa.free(frame_buf);
    const pkt_buf = try gpa.alloc(u8, 4096);
    defer gpa.free(pkt_buf);

    var file = try std.Io.Dir.cwd().createFile(io, out_path.?, .{});
    defer file.close(io);

    var offset: usize = 0;
    var n_frames: usize = 0;
    while (offset < pcm.len) : (offset += frame) {
        const take = @min(frame, pcm.len - offset);
        @memcpy(frame_buf[0..take], pcm[offset .. offset + take]);
        if (take < frame) @memset(frame_buf[take..], 0); // zero-pad the tail
        const pkt = try enc.encode(frame_buf, pkt_buf);
        var len: [4]u8 = undefined;
        writeU32le(&len, @intCast(pkt.len));
        try file.writeStreamingAll(io, &len);
        try file.writeStreamingAll(io, pkt);
        n_frames += 1;
    }
    try printErr(
        io,
        "wavopus: wrote {d} frames (20 ms, {d} kbps, {s}) -> {s}\n",
        .{ n_frames, bitrate_kbps, chName(wav.channels), out_path.? },
    );
}

// ---------------------------------------------------------------------
// decode: opus -> wav
// ---------------------------------------------------------------------

fn decode(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) !void {
    var out_rate: u32 = DEFAULT_OUT_RATE;
    var channels: u8 = DEFAULT_CHANNELS;
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-r") and i + 1 < args.len) {
            i += 1;
            out_rate = parseUint(u32, args[i]) catch return badUsage(io, "invalid -r value");
        } else if (std.mem.eql(u8, args[i], "-c") and i + 1 < args.len) {
            i += 1;
            const c: u32 = parseUint(u32, args[i]) catch return badUsage(io, "invalid -c value");
            if (c != 1 and c != 2) return badUsage(io, "channels must be 1 or 2");
            channels = @intCast(c);
        } else if (in_path == null) {
            in_path = args[i];
        } else {
            out_path = args[i];
        }
    }
    if (in_path == null or out_path == null) return badUsage(io, "decode needs <in.opus> <out.wav>");
    if (std.mem.findScalar(u32, &opus.SampleRates, out_rate) == null)
        return badUsage(io, "rate must be 8000/12000/16000/24000/48000 (QEXT 96 kHz is off in this build)");

    const data = try std.Io.Dir.cwd().readFileAlloc(io, in_path.?, gpa, .unlimited);
    defer gpa.free(data);

    // --- the actual zopus usage, decode side ---
    var dec = try opus.Decoder.init(out_rate, channels);
    defer dec.deinit();

    const frame: usize = out_rate / 1000 * FRAME_MS * channels;
    const frame_buf = try gpa.alloc(i16, frame);
    defer gpa.free(frame_buf);

    var pcm = std.ArrayList(i16).empty;
    defer pcm.deinit(gpa);

    var pos: usize = 0;
    var n_packets: usize = 0;
    while (pos + 4 <= data.len) {
        const len = readU32le(data[pos .. pos + 4]);
        pos += 4;
        if (pos + len > data.len) return error.BadOpusFile;
        const n = try dec.decode(data[pos .. pos + len], frame_buf);
        try pcm.appendSlice(gpa, frame_buf[0 .. n * channels]);
        pos += @intCast(len);
        n_packets += 1;
    }
    if (n_packets == 0) return error.BadOpusFile;

    try writeWav(io, out_path.?, out_rate, pcm.items, channels);
    const ms: f64 = (@as(f64, @floatFromInt(pcm.items.len)) / @as(f64, @floatFromInt(channels)) / @as(f64, @floatFromInt(out_rate))) * 1000;
    try printErr(
        io,
        "wavopus: {d} packets -> {d} Hz {s} PCM ({d:.1} ms) -> {s}\n",
        .{ n_packets, out_rate, chName(channels), ms, out_path.? },
    );
}

// ---------------------------------------------------------------------
// WAV I/O (16-bit PCM only)
// ---------------------------------------------------------------------

const Wav = struct {
    rate: u32,
    channels: u8,
    samples: []i16, // interleaved, owned by the caller (gpa)

    fn readFrom(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Wav {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(data);

        if (data.len < 44 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE"))
            return error.NotAWave;

        var rate: u32 = 0;
        var channels: u8 = 0;
        var bits: u16 = 0;
        var saw_fmt = false;
        var pos: usize = 12;
        while (pos + 8 <= data.len) {
            const id = data[pos .. pos + 4];
            const size = readU32le(data[pos + 4 .. pos + 8]);
            pos += 8;
            if (pos + size > data.len) return error.TruncatedWave;
            const body = data[pos .. pos + size];
            if (std.mem.eql(u8, id, "fmt ")) {
                if (body.len < 16) return error.BadWave;
                const audio_fmt = readU16le(body[0..2]);
                if (audio_fmt != 1) return error.NotPcm; // 1 == PCM
                channels = body[2];
                rate = readU32le(body[4..8]);
                bits = readU16le(body[14..16]);
                saw_fmt = true;
            } else if (std.mem.eql(u8, id, "data")) {
                if (!saw_fmt) return error.BadWave;
                if (bits != 16) return error.Not16BitPcm;
                if (body.len % 2 != 0) return error.BadWave;
                const n = body.len / 2;
                const samples = try gpa.alloc(i16, n);
                for (samples, 0..) |*s, k| s.* = readI16le(body[2 * k .. 2 * k + 2]);
                return .{ .rate = rate, .channels = channels, .samples = samples };
            }
            pos += size + (size % 2); // chunks are word-aligned
        }
        return error.NoDataChunk;
    }
};

fn readWav(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Wav {
    return Wav.readFrom(io, gpa, path) catch |err| switch (err) {
        error.NotAWave => {
            try printErr(io, "wavopus: {s} is not a RIFF/WAVE file\n", .{path});
            return err;
        },
        error.NotPcm, error.Not16BitPcm => {
            try printErr(io, "wavopus: only 16-bit PCM WAV is supported (no float/8-bit/IMA)\n", .{});
            return err;
        },
        else => err,
    };
}

fn writeWav(io: std.Io, path: []const u8, rate: u32, samples: []const i16, channels: u8) !void {
    const data_bytes = std.mem.sliceAsBytes(samples);
    var header: [44]u8 = undefined;
    @memcpy(header[0..4], "RIFF");
    writeU32le(header[4..8], @intCast(36 + data_bytes.len));
    @memcpy(header[8..12], "WAVE");
    @memcpy(header[12..16], "fmt ");
    writeU32le(header[16..20], 16); // fmt chunk size
    writeU16le(header[20..22], 1); // PCM
    writeU16le(header[22..24], channels);
    writeU32le(header[24..28], rate);
    writeU32le(header[28..32], rate * channels * 2);
    writeU16le(header[32..34], channels * 2);
    writeU16le(header[34..36], 16);
    @memcpy(header[36..40], "data");
    writeU32le(header[40..44], @intCast(data_bytes.len));

    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &header);
    try file.writeStreamingAll(io, data_bytes);
}

// ---------------------------------------------------------------------
// Demo-grade linear resampler (interleaved, per channel).
// Not for real audio work - it just lets the CLI accept 44.1 kHz files.
// ---------------------------------------------------------------------

fn resampleLinear(
    gpa: std.mem.Allocator,
    src: []const i16,
    channels: u8,
    in_rate: u32,
    out_rate: u32,
) ![]i16 {
    const n_in = src.len / channels;
    const ratio = @as(f64, @floatFromInt(in_rate)) / @as(f64, @floatFromInt(out_rate));
    const n_out_f = std.math.ceil(@as(f64, @floatFromInt(n_in)) / ratio);
    const n_out: usize = @as(usize, @intFromFloat(n_out_f));
    const out = try gpa.alloc(i16, n_out * channels);
    for (0..n_out) |i| {
        const pos = @as(f64, @floatFromInt(i)) * ratio;
        const i_lo_f = std.math.floor(pos);
        const i_lo: usize = @min(@as(usize, @intFromFloat(i_lo_f)), n_in - 1);
        const i_hi: usize = @min(i_lo + 1, n_in - 1);
        const frac = pos - @as(f64, @floatFromInt(i_lo));
        for (0..channels) |ch| {
            const a = @as(f64, @floatFromInt(src[i_lo * channels + ch]));
            const b = @as(f64, @floatFromInt(src[i_hi * channels + ch]));
            out[i * channels + ch] = @intFromFloat(a + (b - a) * frac);
        }
    }
    return out;
}

// ---------------------------------------------------------------------
// Little-endian helpers (WAV is little-endian; kept explicit so the
// format handling is visible without std API archaeology).
// ---------------------------------------------------------------------

fn readU16le(b: []const u8) u16 {
    return @as(u16, b[0]) | (@as(u16, b[1]) << 8);
}

fn readU32le(b: []const u8) u32 {
    return @as(u32, b[0]) |
        (@as(u32, b[1]) << 8) |
        (@as(u32, b[2]) << 16) |
        (@as(u32, b[3]) << 24);
}

fn readI16le(b: []const u8) i16 {
    return @bitCast(readU16le(b));
}

fn writeU16le(b: []u8, v: u16) void {
    b[0] = @intCast(v & 0xff);
    b[1] = @intCast(v >> 8);
}

fn writeU32le(b: []u8, v: u32) void {
    b[0] = @intCast(v & 0xff);
    b[1] = @intCast((v >> 8) & 0xff);
    b[2] = @intCast((v >> 16) & 0xff);
    b[3] = @intCast(v >> 24);
}

// ---------------------------------------------------------------------
// small helpers
// ---------------------------------------------------------------------

fn parseUint(comptime T: type, text: []const u8) error{InvalidNumber}!T {
    return std.fmt.parseInt(T, text, 10) catch return error.InvalidNumber;
}

fn chName(channels: u8) []const u8 {
    return if (channels == 1) "mono" else "stereo";
}

fn usage(io: std.Io) !void {
    const text =
        \\Usage:
        \\  wavopus encode <in.wav> <out.opus> [-b kbps]     (default 32)
        \\  wavopus decode <in.opus> <out.wav> [-r rate] [-c channels]
        \\
        \\Input: 16-bit PCM WAV, mono or stereo. Non-48 kHz input is
        \\linear-resampled to 48 kHz (demo-grade) before encoding.
        \\Decoding: -r is the output sample rate (8000/12000/16000/24000/48000,
        \\default 48000), -c the channel count (1 or 2, default 2). Opus
        \\packets do not carry the original rate/channels, so choose them.
        \\Opus file: raw length-prefixed packets, [u32 LE len][bytes]...
    ;
    try printOut(io, "{s}", .{text});
}

fn badUsage(io: std.Io, msg: []const u8) error{WriteFailed}!void {
    printErr(io, "wavopus: {s}\n", .{msg}) catch return error.WriteFailed;
    usage(io) catch return error.WriteFailed;
    std.process.exit(2);
}

fn printOut(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    try w.interface.print(fmt, args);
    try w.flush();
}

fn printErr(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    try w.interface.print(fmt, args);
    try w.flush();
}

// ---------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------

test "resampleLinear: same rate is identity" {
    const gpa = std.heap.page_allocator;
    const in = [_]i16{ 0, 100, -100, 200 };
    const out = try resampleLinear(gpa, &in, 1, 48_000, 48_000);
    defer gpa.free(out);
    try std.testing.expectEqualSlices(i16, &in, out);
}

test "resampleLinear: half rate halves the length" {
    const gpa = std.heap.page_allocator;
    const in = [_]i16{ 0, 100, 200, 300, 400, 500, 600, 700 };
    const out = try resampleLinear(gpa, &in, 1, 48_000, 24_000);
    defer gpa.free(out);
    try std.testing.expectEqual(@as(usize, 4), out.len);
}

test "wav round trip: encode a 20 ms tone, decode it back" {
    const gpa = std.heap.page_allocator;
    // 20 ms of 440 Hz, mono, 48 kHz = one valid Opus frame (960 samples).
    const n: usize = 960;
    const pcm = try gpa.alloc(i16, n);
    defer gpa.free(pcm);
    for (pcm, 0..) |*s, i| s.* = @intFromFloat(10000 * std.math.sin(@as(f64, @floatFromInt(i)) * std.math.pi * 2 * 440 / 48_000));

    var enc = try opus.Encoder.init(48_000, 1, .audio);
    defer enc.deinit();
    try enc.setBitrate(32_000);
    const pkt_buf = try gpa.alloc(u8, 4096);
    defer gpa.free(pkt_buf);
    const pkt = try enc.encode(pcm, pkt_buf); // 960 samples = one valid frame

    var dec = try opus.Decoder.init(48_000, 1);
    defer dec.deinit();
    const out = try gpa.alloc(i16, n);
    defer gpa.free(out);
    const got = try dec.decode(pkt, out);
    try std.testing.expectEqual(n, got);
}