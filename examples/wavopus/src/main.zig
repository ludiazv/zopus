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
//!   * zop: a 16-byte header (magic, pre-skip, rate, channels, frame
//!     length) followed by length-prefixed packets, each stored as
//!     [u32 little-endian byte length][packet bytes]. This is not the
//!     Ogg container; it is just enough framing for the two files to
//!     round-trip - including the codec's pre-skip, so the decoded
//!     WAV lines up with the input. (A real product would write
//!     Ogg/Opus, which carries the same pre-skip in its header.)
//!
//! Usage:
//!   wavopus encode <in.wav> <out.zop> [-b kbps]
//!   wavopus decode <in.zop> <out.wav> [-r rate] [-c channels]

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
    var n_positional: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-b") and i + 1 < args.len) {
            i += 1;
            bitrate_kbps = parseUint(u32, args[i]) catch return badUsage(io, "invalid -b value", .{});
        } else {
            n_positional += 1;
            if (in_path == null) {
                in_path = args[i];
            } else {
                out_path = args[i];
            }
        }
    }
    if (in_path == null or out_path == null) return badUsage(io, "encode needs <in.wav> <out.zop>", .{});
    if (n_positional > 2)
        return badUsage(io, "encode takes exactly two paths (found {d}); extras are rejected, not silently ignored", .{n_positional});
    if (bitrate_kbps < 1 or bitrate_kbps > 510)
        return badUsage(io, "bitrate must be 1..510 kbps", .{});

    const wav = try readWav(io, gpa, in_path.?);
    defer gpa.free(wav.samples);
    if (wav.samples.len == 0)
        return badUsage(io, "input WAV has no samples", .{});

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

    // The codec's delay in samples per channel: the decoded stream
    // starts this far behind the input, so record it for the decoder.
    const preskip: u32 = @as(u32, @intCast(try enc.getLookahead()));
    var hdr: [16]u8 = undefined;
    writeHeader(&hdr, .{
        .preskip = preskip,
        .rate = ENC_RATE,
        .channels = wav.channels,
        .reserved = 0,
    });

    var file = try std.Io.Dir.cwd().createFile(io, out_path.?, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &hdr);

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
        "wavopus: wrote {d} frames (20 ms, {d} kbps, {s}, pre-skip {d} samples) -> {s}\n",
        .{ n_frames, bitrate_kbps, chName(wav.channels), preskip, out_path.? },
    );
}

// ---------------------------------------------------------------------
// decode: opus -> wav
// ---------------------------------------------------------------------

fn decode(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) !void {
    var out_rate: u32 = DEFAULT_OUT_RATE;
    var channels: u8 = DEFAULT_CHANNELS;
    var rate_given = false;
    var channels_given = false;
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var n_positional: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-r") and i + 1 < args.len) {
            i += 1;
            out_rate = parseUint(u32, args[i]) catch return badUsage(io, "invalid -r value", .{});
            rate_given = true;
        } else if (std.mem.eql(u8, args[i], "-c") and i + 1 < args.len) {
            i += 1;
            const c: u32 = parseUint(u32, args[i]) catch return badUsage(io, "invalid -c value", .{});
            if (c != 1 and c != 2) return badUsage(io, "channels must be 1 or 2", .{});
            channels = @intCast(c);
            channels_given = true;
        } else {
            n_positional += 1;
            if (in_path == null) {
                in_path = args[i];
            } else {
                out_path = args[i];
            }
        }
    }
    if (in_path == null or out_path == null) return badUsage(io, "decode needs <in.zop> <out.wav>", .{});
    if (n_positional > 2)
        return badUsage(io, "decode takes exactly two paths (found {d}); extras are rejected, not silently ignored", .{n_positional});

    const data = try std.Io.Dir.cwd().readFileAlloc(io, in_path.?, gpa, .unlimited);
    defer gpa.free(data);

    // The container records the rate/channels it was encoded for; the
    // flags, when given, override it.
    const hdr = readHeader(data) catch {
        try printErr(io, "wavopus: not a .zop file (bad magic, truncated header, or empty)\n", .{});
        return error.BadOpusFile;
    };
    if (!rate_given) out_rate = hdr.rate;
    if (!channels_given) channels = hdr.channels;
    if (std.mem.findScalar(u32, &opus.SampleRates, out_rate) == null)
        return badUsage(io, "rate must be 8000/12000/16000/24000/48000 (QEXT 96 kHz is off in this build)", .{});
    if (channels != 1 and channels != 2)
        return badUsage(io, "channels must be 1 or 2", .{});

    // --- the actual zopus usage, decode side ---
    const pcm = decodeData(gpa, data, out_rate, channels, hdr.preskip) catch |err| {
        if (err == error.BadOpusFile)
            try printErr(io, "wavopus: not a .zop file (truncated stream, corrupt header, or pre-skip eats the whole stream)\n", .{});
        return err;
    };
    defer gpa.free(pcm);

    try writeWav(io, out_path.?, out_rate, pcm, channels);
    const dropped: u32 = scalePreskip(hdr.preskip, out_rate) * channels;
    const ms: f64 = (@as(f64, @floatFromInt(pcm.len)) / @as(f64, @floatFromInt(channels)) / @as(f64, @floatFromInt(out_rate))) * 1000;
    try printErr(
        io,
        "wavopus: {d} Hz {s} PCM ({d:.1} ms, {d} pre-skip samples dropped) -> {s}\n",
        .{ out_rate, chName(channels), ms, dropped, out_path.? },
    );
}

// ---------------------------------------------------------------------
// .zop container: 16-byte header + length-prefixed Opus packets.
//
//   [0..6]   "ZOPUS1" magic
//   [6..10]  u32 LE pre-skip: samples per channel to drop from the
//            decoded stream (the codec's OPUS_GET_LOOKAHEAD delay)
//   [10..14] u32 LE sample rate to decode at
//   [14]     u8   channels
//   [15]     u8   reserved, written 0 (the frame length is implicit in
//                  the packets; the field existed but nothing read it,
//                  which is how unused fields rot)
//
// The pre-skip is what makes a WAV->WAV round trip aligned: the first
// samples of the decoded stream are the codec filling its delay
// buffer, not the input.
// ---------------------------------------------------------------------

const MAGIC: []const u8 = "ZOPUS1";
const HEADER_LEN: usize = 16;

const ContainerHeader = struct {
    preskip: u32,
    rate: u32,
    channels: u8,
    reserved: u8, // must be 0
};

fn writeHeader(buf: []u8, h: ContainerHeader) void {
    @memcpy(buf[0..6], MAGIC);
    writeU32le(buf[6..10], h.preskip);
    writeU32le(buf[10..14], h.rate);
    buf[14] = h.channels;
    buf[15] = 0;
}

fn readHeader(data: []const u8) error{BadOpusFile}!ContainerHeader {
    if (data.len < HEADER_LEN or !std.mem.eql(u8, data[0..6], MAGIC))
        return error.BadOpusFile;
    if (data[15] != 0) return error.BadOpusFile; // reserved: 0
    return .{
        .preskip = readU32le(data[6..10]),
        .rate = readU32le(data[10..14]),
        .channels = data[14],
        .reserved = 0,
    };
}

/// The pre-skip is recorded at 48 kHz (the rate the encoder always
/// ran at); the codec's delay scales proportionally with the decode
/// rate (measured with a t=0 click: 312 @48k, 156 @24k, 52 @8k).
/// Dropping preskip un-scaled over-trims 2x at 24 kHz and 6x at
/// 8 kHz - enough to delete the beginning of the stream.
fn scalePreskip(preskip_48k: u32, rate: u32) u32 {
    // The result is always <= preskip_48k (rate <= 48000), so the
    // cast cannot truncate.
    return @as(u32, @intCast(@divFloor(@as(u64, preskip_48k) * @as(u64, rate), 48_000)));
}

/// Decodes a whole container (header + packets) into interleaved PCM,
/// dropping the pre-skip (scaled to the decode rate). The result is
/// owned by gpa. The decode buffer is sized for 120 ms - the largest
/// legal Opus packet - so streams using 60 ms frames (common in real
/// .opus files) work too.
fn decodeData(
    gpa: std.mem.Allocator,
    data: []const u8,
    rate: u32,
    channels: u8,
    preskip: u32,
) ![]i16 {
    var dec = try opus.Decoder.init(rate, channels);
    defer dec.deinit();

    const frame: usize = rate / 1000 * 120 * channels;
    const frame_buf = try gpa.alloc(i16, frame);
    defer gpa.free(frame_buf);

    var pcm = std.ArrayList(i16).empty;
    defer pcm.deinit(gpa);

    var pos: usize = HEADER_LEN;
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

    const start: usize = @min(scalePreskip(preskip, rate) * channels, pcm.items.len);
    if (start >= pcm.items.len)
        return error.BadOpusFile; // pre-skip eats the whole stream: corrupt header
    const out = try gpa.alloc(i16, pcm.items.len - start);
    @memcpy(out, pcm.items[start..]);
    return out; // owned by the caller (gpa)
}

// ---------------------------------------------------------------------
// WAV I/O (16-bit PCM only)
// ---------------------------------------------------------------------

const Wav = struct {
    rate: u32,
    channels: u8,
    samples: []i16, // interleaved, owned by the caller (gpa)

    /// Pure parser over the file bytes (the unit tests drive this
    /// directly with crafted buffers).
    fn parse(data: []const u8, gpa: std.mem.Allocator) !Wav {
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
                // The channels/rate/bits offsets are identical in
                // WAVE_FORMAT_PCM (16-byte body) and
                // WAVE_FORMAT_EXTENSIBLE (40-byte body).
                const ch16 = readU16le(body[2..4]); // it is a u16, read it as one
                rate = readU32le(body[4..8]);
                bits = readU16le(body[14..16]);
                // WAVEFORMATEXTENSIBLE: 40-byte body
                //   [0..16)  base WAVEFORMAT fields (shared with PCM)
                //   [16..18) cbSize = 22
                //   [18..20) wValidBitsPerSample
                //   [20..24) dwChannelMask
                //   [24..40) SubFormat GUID - first two bytes LE carry
                //            the real format (1 = PCM, 3 = IEEE float).
                if (audio_fmt != 1 and !(
                    audio_fmt == 0xFFFE and body.len >= 40 and
                    readU16le(body[16..18]) == 22 and
                    body[24] == 1 and body[25] == 0
                )) return error.NotPcm;
                if (ch16 != 1 and ch16 != 2) return error.UnsupportedChannels;
                if (rate == 0) return error.BadWave; // would divide by zero in the resampler
                channels = @intCast(ch16);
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

    fn readFrom(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Wav {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(data);
        return parse(data, gpa);
    }
};

fn readWav(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Wav {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(data);
    return Wav.parse(data, gpa) catch |err| switch (err) {
        error.NotAWave => {
            try printErr(io, "wavopus: {s} is not a RIFF/WAVE file\n", .{path});
            return err;
        },
        error.NotPcm, error.Not16BitPcm => {
            try printErr(io, "wavopus: only 16-bit PCM WAV is supported (no float/8-bit/IMA)\n", .{});
            return err;
        },
        error.UnsupportedChannels => {
            try printErr(io, "wavopus: mono or stereo only\n", .{});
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
        \\  wavopus encode <in.wav> <out.zop> [-b kbps]     (default 32)
        \\  wavopus decode <in.zop> <out.wav> [-r rate] [-c channels]
        \\
        \\Input: 16-bit PCM WAV, mono or stereo. Non-48 kHz input is
        \\linear-resampled to 48 kHz (demo-grade) before encoding.
        \\Decoding: the .zop header records the rate/channels it was
        \\encoded for; -r and -c override it when given.
        \\zop file: 16-byte header (magic, pre-skip, rate, channels,
        \\frame ms) + [u32 LE len][packet bytes]... Not Ogg/Opus.
    ;
    try printOut(io, "{s}", .{text});
}

fn badUsage(io: std.Io, comptime msg: []const u8, args: anytype) void {
    // Prints and exits; there is no recoverable path, so an error set
    // would be dead weight. Callers use `return badUsage(...)`.
    printErr(io, "wavopus: " ++ msg ++ "\n", args) catch {};
    usage(io) catch {};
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
    const gpa = std.testing.allocator;
    const in = [_]i16{ 0, 100, -100, 200 };
    const out = try resampleLinear(gpa, &in, 1, 48_000, 48_000);
    defer gpa.free(out);
    try std.testing.expectEqualSlices(i16, &in, out);
}

test "resampleLinear: half rate halves the length" {
    const gpa = std.testing.allocator;
    const in = [_]i16{ 0, 100, 200, 300, 400, 500, 600, 700 };
    const out = try resampleLinear(gpa, &in, 1, 48_000, 24_000);
    defer gpa.free(out);
    try std.testing.expectEqual(@as(usize, 4), out.len);
}

test "wav round trip: encode a 20 ms tone, decode it back" {
    const gpa = std.testing.allocator;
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

// ---------------------------------------------------------------------
// WAV parser tests (crafted buffers drive Wav.parse directly)
// ---------------------------------------------------------------------

/// Fills `buf` with a minimal RIFF/WAVE file: fmt chunk (PCM or
/// EXTENSIBLE) + data chunk. Returns the used prefix.
fn buildWav(
    buf: []u8,
    fmt_tag: u16,
    channels: u16,
    rate: u32,
    bits: u16,
    ext_subformat_hi: u8, // first byte of the EXTENSIBLE sub-format GUID (1 = PCM)
    data: []const u8,
) []u8 {
    var pos: usize = 0;
    @memcpy(buf[pos..][0..4], "RIFF");
    pos += 4;
    const riff_size_at = pos;
    pos += 4;
    @memcpy(buf[pos..][0..4], "WAVE");
    pos += 4;
    @memcpy(buf[pos..][0..4], "fmt ");
    pos += 4;
    const fmt_size: u32 = if (fmt_tag == 0xFFFE) 40 else 16;
    writeU32le(buf[pos..][0..4], fmt_size);
    pos += 4;
    writeU16le(buf[pos..][0..2], fmt_tag);
    pos += 2;
    writeU16le(buf[pos..][0..2], channels);
    pos += 2;
    writeU32le(buf[pos..][0..4], rate);
    pos += 4;
    writeU32le(buf[pos..][0..4], rate * channels * 2);
    pos += 4;
    writeU16le(buf[pos..][0..2], channels * 2);
    pos += 2;
    writeU16le(buf[pos..][0..2], bits);
    pos += 2;
    if (fmt_tag == 0xFFFE) {
        writeU16le(buf[pos..][0..2], 22); // cbSize
        pos += 2;
        writeU16le(buf[pos..][0..2], bits); // valid bits
        pos += 2;
        writeU32le(buf[pos..][0..4], 0x3); // channel mask (FL|FR)
        pos += 4;
        // GUID 000000{K:02x}-0000-0010-8000-00aa00389b71 in memory:
        // Data1 LE(4) Data2 LE(2) Data3 LE(2) Data4 raw(8).
        buf[pos] = ext_subformat_hi;
        buf[pos + 1] = 0;
        @memcpy(
            buf[pos + 2 .. pos + 16],
            &[_]u8{ 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0x00, 0x38, 0x9B, 0x71, 0, 0 },
        );
        pos += 16;
    }
    @memcpy(buf[pos..][0..4], "data");
    pos += 4;
    writeU32le(buf[pos..][0..4], @intCast(data.len));
    pos += 4;
    @memcpy(buf[pos..][0 .. data.len], data);
    pos += data.len;
    writeU32le(buf[riff_size_at..][0..4], @intCast(pos - 8));
    return buf[0..pos];
}

test "wav: parse a standard 16-bit PCM header" {
    const gpa = std.testing.allocator;
    var buf: [100]u8 = undefined;
    const data = [_]u8{ 0x12, 0x34, 0xEF, 0x12 }; // 2 x i16: 0x3412, 0x12ef
    const wav_bytes = buildWav(&buf, 1, 2, 44_100, 16, 0, &data);
    const wav = try Wav.parse(wav_bytes, gpa);
    defer gpa.free(wav.samples);
    try std.testing.expectEqual(@as(u32, 44_100), wav.rate);
    try std.testing.expectEqual(@as(u8, 2), wav.channels);
    try std.testing.expectEqualSlices(i16, &[_]i16{ 0x3412, 0x12ef }, wav.samples);
}

test "wav: odd-sized chunks are word-aligned" {
    // fmt(16) + a 3-byte LIST chunk (odd size, padded) + data.
    const gpa = std.testing.allocator;
    var raw: [100]u8 = undefined;
    const data = [_]u8{ 1, 0, 2, 0 };
    var pos: usize = 0;
    @memcpy(raw[pos..][0..4], "RIFF");
    pos += 4;
    const riff_size_at = pos;
    pos += 4;
    @memcpy(raw[pos..][0..4], "WAVE");
    pos += 4;
    @memcpy(raw[pos..][0..4], "fmt ");
    pos += 4;
    writeU32le(raw[pos..][0..4], 16);
    pos += 4;
    writeU16le(raw[pos..][0..2], 1);
    pos += 2;
    writeU16le(raw[pos..][0..2], 1); // mono
    pos += 2;
    writeU32le(raw[pos..][0..4], 48_000);
    pos += 4;
    writeU32le(raw[pos..][0..4], 48_000 * 2);
    pos += 4;
    writeU16le(raw[pos..][0..2], 2);
    pos += 2;
    writeU16le(raw[pos..][0..2], 16);
    pos += 2;
    @memcpy(raw[pos..][0..4], "LIST");
    pos += 4;
    writeU32le(raw[pos..][0..4], 3); // odd chunk size
    pos += 4;
    @memcpy(raw[pos..][0..3], "abc");
    pos += 3;
    pos += 1; // word-alignment pad
    @memcpy(raw[pos..][0..4], "data");
    pos += 4;
    writeU32le(raw[pos..][0..4], @intCast(data.len));
    pos += 4;
    @memcpy(raw[pos..][0..data.len], &data);
    pos += data.len;
    writeU32le(raw[riff_size_at..][0..4], @intCast(pos - 8));
    const wav = try Wav.parse(raw[0..pos], gpa);
    defer gpa.free(wav.samples);
    try std.testing.expectEqual(@as(u32, 48_000), wav.rate);
    try std.testing.expectEqualSlices(i16, &[_]i16{ 1, 2 }, wav.samples);
}

test "wav: zero channels is rejected, not a division by zero" {
    var buf: [100]u8 = undefined;
    const wav_bytes = buildWav(&buf, 1, 0, 44_100, 16, 0, &[_]u8{ 0, 0 });
    try std.testing.expectError(
        error.UnsupportedChannels,
        Wav.parse(wav_bytes, std.testing.allocator),
    );
}

test "wav: zero sample rate is rejected, not an infinite resample" {
    var buf: [100]u8 = undefined;
    const wav_bytes = buildWav(&buf, 1, 1, 0, 16, 0, &[_]u8{ 0, 0 });
    try std.testing.expectError(error.BadWave, Wav.parse(wav_bytes, std.testing.allocator));
}

test "wav: more than two channels is rejected" {
    var buf: [100]u8 = undefined;
    const wav_bytes = buildWav(&buf, 1, 6, 48_000, 16, 0, &[_]u8{ 0, 0 });
    try std.testing.expectError(
        error.UnsupportedChannels,
        Wav.parse(wav_bytes, std.testing.allocator),
    );
}

test "wav: WAVE_FORMAT_EXTENSIBLE with PCM sub-format is accepted" {
    const gpa = std.testing.allocator;
    var buf: [100]u8 = undefined;
    const data = [_]u8{ 0x00, 0x40 }; // one i16: 0x4000
    const wav_bytes = buildWav(&buf, 0xFFFE, 1, 48_000, 16, 1, &data);
    const wav = try Wav.parse(wav_bytes, gpa);
    defer gpa.free(wav.samples);
    try std.testing.expectEqual(@as(u32, 48_000), wav.rate);
    try std.testing.expectEqualSlices(i16, &[_]i16{ 0x4000 }, wav.samples);
}

test "wav: WAVE_FORMAT_EXTENSIBLE with a non-PCM sub-format is rejected" {
    // IEEE float sub-format GUID (00000003-...-00aa00389b71): rejected
    // because of the GUID, not the channel mask.
    var buf: [100]u8 = undefined;
    const data = [_]u8{ 0, 0 };
    const wav_bytes = buildWav(&buf, 0xFFFE, 1, 48_000, 32, 3, &data); // 3 = IEEE float
    try std.testing.expectError(error.NotPcm, Wav.parse(wav_bytes, std.testing.allocator));
}

/// Tiny fixed-buffer writer for the hand-built fixtures.
const FixtureWriter = struct {
    buf: *[80]u8,
    pos: usize,
    fn put(self: *FixtureWriter, items: []const u8) void {
        @memcpy(self.buf[self.pos..][0..items.len], items);
        self.pos += items.len;
    }
};

test "wav: a spec-conformant extensible file (cbSize 22, GUID at 24) parses" {
    // Built byte-for-byte by hand (independent of buildWav) the way
    // the spec says: 40-byte fmt body, cbSize 22, mask 0x3, PCM GUID.
    var raw: [80]u8 = undefined;
    var w = FixtureWriter{ .buf = &raw, .pos = 0 };
    w.put("RIFF");
    const riff_at = w.pos;
    w.put(&[_]u8{ 0, 0, 0, 0 }); // riff size, fixed below
    w.put("WAVE");
    w.put("fmt ");
    w.put(&[_]u8{ 40, 0, 0, 0 });
    w.put(&[_]u8{ 0xFE, 0xFF }); // wFormatTag = WAVE_FORMAT_EXTENSIBLE
    w.put(&[_]u8{ 1, 0 }); // mono
    w.put(&[_]u8{ 0x80, 0xBB, 0, 0 }); // 48000
    w.put(&[_]u8{ 0, 0x77, 0x7D, 0 }); // byterate 96000
    w.put(&[_]u8{ 2, 0 }); // block align
    w.put(&[_]u8{ 16, 0 }); // bits
    w.put(&[_]u8{ 22, 0 }); // cbSize
    w.put(&[_]u8{ 16, 0 }); // valid bits
    w.put(&[_]u8{ 3, 0, 0, 0 }); // mask FL|FR
    // SubFormat GUID 00000001-0000-0010-8000-00aa00389b71 (PCM)
    w.put(&[_]u8{ 1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0x00, 0x38, 0x9B, 0x71 });
    w.put("data");
    w.put(&[_]u8{ 2, 0, 0, 0 });
    w.put(&[_]u8{ 0x40, 0 }); // 0x0040
    raw[riff_at] = @intCast(w.pos - 8);
    raw[riff_at + 1] = @as(u8, @intCast((w.pos - 8) >> 8));
    raw[riff_at + 2] = @as(u8, @intCast((w.pos - 8) >> 16));
    raw[riff_at + 3] = @as(u8, @intCast((w.pos - 8) >> 24));

    const gpa = std.testing.allocator;
    const wav = try Wav.parse(raw[0..w.pos], gpa);
    defer gpa.free(wav.samples);
    try std.testing.expectEqual(@as(u32, 48_000), wav.rate);
    try std.testing.expectEqual(@as(u8, 1), wav.channels);
    try std.testing.expectEqualSlices(i16, &[_]i16{ 0x0040 }, wav.samples);
}

// ---------------------------------------------------------------------
// container tests
// ---------------------------------------------------------------------

test "container: header round trip" {
    var hdr: [16]u8 = undefined;
    writeHeader(&hdr, .{ .preskip = 312, .rate = 48_000, .channels = 2, .reserved = 0 });
    const h = try readHeader(&hdr);
    try std.testing.expectEqual(@as(u32, 312), h.preskip);
    try std.testing.expectEqual(@as(u32, 48_000), h.rate);
    try std.testing.expectEqual(@as(u8, 2), h.channels);
    try std.testing.expectEqual(@as(u8, 0), h.reserved);
}

test "container: a non-zero reserved byte is rejected" {
    var hdr: [16]u8 = undefined;
    writeHeader(&hdr, .{ .preskip = 312, .rate = 48_000, .channels = 2, .reserved = 0 });
    hdr[15] = 7;
    try std.testing.expectError(error.BadOpusFile, readHeader(&hdr));
}

test "container: preskip=0xFFFFFFFF cannot produce an empty stream" {
    // Corrupt header: the scaled pre-skip would consume everything.
    const gpa = std.testing.allocator;
    var hdr: [16]u8 = undefined;
    writeHeader(&hdr, .{ .preskip = 0xFFFFFFFF, .rate = 48_000, .channels = 1, .reserved = 0 });
    var enc = try opus.Encoder.init(48_000, 1, .audio);
    defer enc.deinit();
    var pcm = std.mem.zeroes([960]i16); // one 20 ms mono frame
    for (&pcm, 0..) |*s, i| s.* = @intFromFloat(1000 * std.math.sin(@as(f64, @floatFromInt(i)) * std.math.pi * 4));
    const pkt_buf = try gpa.alloc(u8, 1024);
    defer gpa.free(pkt_buf);
    const pkt = try enc.encode(&pcm, pkt_buf);
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..16], &hdr);
    writeU32le(buf[16..20], @intCast(pkt.len));
    @memcpy(buf[20..][0..pkt.len], pkt);
    try std.testing.expectError(
        error.BadOpusFile,
        decodeData(gpa, buf[0 .. 20 + pkt.len], 48_000, 1, 0xFFFFFFFF),
    );
}

test "container: preskip scales to the decode rate" {
    // 20 ms mono at 48 kHz: 960 samples. Pre-skip 312 @48k scales to
    // 156 @24k and 52 @8k (312 * rate / 48000).
    try std.testing.expectEqual(@as(u32, 156), scalePreskip(312, 24_000));
    try std.testing.expectEqual(@as(u32, 52), scalePreskip(312, 8_000));
    try std.testing.expectEqual(@as(u32, 312), scalePreskip(312, 48_000));
    try std.testing.expectEqual(@as(u32, 78), scalePreskip(312, 12_000));
    try std.testing.expectEqual(@as(u32, 104), scalePreskip(312, 16_000));
}

test "container: a short or badly-magic file is rejected" {
    var hdr: [16]u8 = undefined;
    writeHeader(&hdr, .{ .preskip = 0, .rate = 48_000, .channels = 1, .reserved = 0 });
    hdr[0] = 'X';
    try std.testing.expectError(error.BadOpusFile, readHeader(&hdr));
    try std.testing.expectError(error.BadOpusFile, readHeader(hdr[0..8]));
}

test "container: 60 ms packets decode (buffer sized for the 120 ms max)" {
    // The old decode buffer was 20 ms; a legal 60 ms packet failed it
    // with BufferTooSmall. Real .opus files use 60 ms frames often.
    const gpa = std.testing.allocator;
    const n: usize = 48_000 / 1000 * 60; // one 60 ms mono frame

    const pcm = try gpa.alloc(i16, n);
    defer gpa.free(pcm);
    for (pcm, 0..) |*s, i| s.* = @intFromFloat(10000 * std.math.sin(@as(f64, @floatFromInt(i)) * std.math.pi * 2 * 440 / 48_000));

    var enc = try opus.Encoder.init(48_000, 1, .audio);
    defer enc.deinit();
    try enc.setBitrate(32_000);
    const preskip: u32 = @as(u32, @intCast(try enc.getLookahead()));

    const pkt_buf = try gpa.alloc(u8, 4096);
    defer gpa.free(pkt_buf);
    var buf: [16 + 2 * (4 + 4096)]u8 = undefined;
    writeHeader(&buf, .{ .preskip = preskip, .rate = 48_000, .channels = 1, .reserved = 0 });
    var pos: usize = 16;
    // two consecutive 60 ms packets
    for (0..2) |_| {
        const pkt = try enc.encode(pcm, pkt_buf);
        writeU32le(buf[pos..][0..4], @intCast(pkt.len));
        pos += 4;
        @memcpy(buf[pos..][0 .. pkt.len], pkt);
        pos += pkt.len;
    }

    const out = try decodeData(gpa, buf[0..pos], 48_000, 1, preskip);
    defer gpa.free(out);
    try std.testing.expectEqual(2 * n - preskip, out.len);
}
