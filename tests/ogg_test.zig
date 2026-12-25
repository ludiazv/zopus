//! Ogg/Opus container tests (Stage 2): Writer, PacketReader, Reader.
//!
//! Writer tests are added first; PacketReader/Reader tests follow in
//! the same file as those layers land.

const std = @import("std");
const opus = @import("opus");
const ogg = @import("ogg");

const alloc = std.testing.allocator;

/// Writes `byte_count` bytes... (helper replaced by page parsing below)
fn pageBody(data: []const u8, pos: *usize) ![]const u8 {
    try std.testing.expect(data.len >= pos.* + 27);
    try std.testing.expectEqualStrings("OggS", data[pos.* .. pos.* + 4]);
    try std.testing.expectEqual(@as(u8, 0), data[pos.* + 4]); // version
    const nseg = data[pos.* + 26];
    try std.testing.expect(data.len >= pos.* + 27 + nseg);
    var body_len: usize = 0;
    for (data[pos.* + 27 .. pos.* + 27 + nseg]) |seg| body_len += seg;
    try std.testing.expect(data.len >= pos.* + 27 + nseg + body_len);
    const body = data[pos.* + 27 + nseg .. pos.* + 27 + nseg + body_len];
    pos.* += 27 + nseg + body_len;
    return body;
}

fn granuleAt(data: []const u8, pos: usize) i64 {
    var g: i64 = 0;
    for (0..8) |i| g |= @as(i64, data[pos + 6 + i]) << @as(u6, @intCast(i * 8));
    return g;
}

test "ogg writer: OpusHead alone on BOS page, OpusTags ends page 2" {
    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 4096);
    defer aw.deinit();
    const w = &aw.writer;

    var writer = try ogg.Writer.init(alloc, .{
        .channels = 1,
        .input_sample_rate = 16_000,
        .pre_skip = 312,
        .serial = 0x1234,
        .comments = &.{"ENCODER=test"},
    });
    defer writer.deinit();
    try writer.writeHeaders(w);

    const data = aw.writer.buffer[0..aw.writer.end];
    var pos: usize = 0;
    try std.testing.expectEqual(@as(u8, 2), data[5]); // BOS flag
    try std.testing.expectEqual(@as(i64, 0), granuleAt(data, 0));
    const head = try pageBody(data, &pos);
    try std.testing.expectEqual(@as(usize, 19), head.len);
    try std.testing.expectEqualStrings("OpusHead", head[0..8]);
    try std.testing.expectEqual(@as(u8, 1), head[8]);
    try std.testing.expectEqual(@as(u8, 1), head[9]);
    try std.testing.expectEqual(@as(u16, 312), std.mem.readInt(u16, head[10..12], .little));
    try std.testing.expectEqual(@as(u32, 16_000), std.mem.readInt(u32, head[12..16], .little));
    try std.testing.expectEqual(@as(u8, 0), head[18]); // mapping family 0

    try std.testing.expectEqual(@as(u8, 0), data[pos + 5]); // not BOS
    try std.testing.expectEqual(@as(i64, 0), granuleAt(data, pos));
    const tags = try pageBody(data, &pos);
    try std.testing.expectEqualStrings("OpusTags", tags[0..8]);
    try std.testing.expect(pos == data.len); // nothing after the two pages
}

test "ogg writer: empty packet and pre-header writes are errors" {
    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 4096);
    defer aw.deinit();
    const w = &aw.writer;
    var writer = try ogg.Writer.init(alloc, .{
        .channels = 1,
        .input_sample_rate = 48_000,
        .pre_skip = 312,
        .serial = 7,
    });
    defer writer.deinit();
    try std.testing.expectError(ogg.Error.InvalidState, writer.flush(w));
    try writer.writeHeaders(w);
    try std.testing.expectError(ogg.Error.BadArg, writer.writePacket(w, &[_]u8{}));
    try std.testing.expectError(ogg.Error.BadArg, writer.finish(w, 0)); // nothing held
}

fn sineI16(rate: u32, channels: u8, n: usize) ![]i16 {
    const pcm = try alloc.alloc(i16, n * channels);
    const inc = 2.0 * std.math.pi * 440.0 / @as(f64, @floatFromInt(rate));
    for (0..n) |i| {
        const v: i16 = @intCast(@as(i32, @intFromFloat(@round(0.3 * 32767.0 * @sin(inc * @as(f64, @floatFromInt(i)))))));
        for (0..channels) |ch| pcm[i * channels + ch] = v;
    }
    return pcm;
}

/// Encodes `input_samples` of 440 Hz sine (padded with silence as
/// needed) at 20 ms frames and returns the whole .opus file.
fn makeFile(rate: u32, channels: u8, input_samples: usize) !std.ArrayList(u8) {
    var enc = try opus.Encoder.init(rate, channels, .voip);
    defer enc.deinit();
    try enc.setBitrate(24_000);
    const frame = rate / 50; // 20 ms
    const total_encoded = try enc.trailingSilence(frame, input_samples) + input_samples;
    const pcm = try sineI16(rate, channels, total_encoded);
    defer alloc.free(pcm);
    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 65536);
    defer aw.deinit();
    const w = &aw.writer;
    var writer = try ogg.Writer.init(alloc, .{
        .channels = channels,
        .input_sample_rate = rate,
        .pre_skip = try enc.preSkip48k(),
        .serial = 42,
    });
    defer writer.deinit();
    try writer.writeHeaders(w);
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    var offset: usize = 0;
    while (offset < total_encoded) : (offset += frame) {
        const pkt = try enc.encode(pcm[offset * channels .. (offset + frame) * channels], out_buf);
        try writer.writePacket(w, pkt);
    }
    try writer.finish(w, @intCast(input_samples * 48_000 / rate));
    return aw.toArrayList();
}

fn readAll(data: []const u8) ![]f32 {
    var src = ogg.SliceSource.init(data);
    var reader = try ogg.Reader.init(alloc, src.source(), .{});
    defer reader.deinit();
    var out = std.ArrayList(f32).empty;
    errdefer out.deinit(alloc);
    const channels = reader.head().channels;
    var chunk: [1024]f32 = undefined;
    while (true) {
        const n = try reader.read(&chunk);
        if (n == 0) break;
        try out.appendSlice(alloc, chunk[0 .. n * channels]);
    }
    return out.toOwnedSlice(alloc);
}

test "ogg round trip: exact length for boundary sizes" {
    for ([_]usize{ 0, 1, 959, 960, 961 }) |n| {
        var file = try makeFile(48_000, 1, n);
        defer file.deinit(alloc);
        const decoded = try readAll(file.items);
        defer alloc.free(decoded);
        try std.testing.expectEqual(n, decoded.len);
    }
    var file = try makeFile(48_000, 1, 48_000);
    defer file.deinit(alloc);
    const decoded = try readAll(file.items);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000), decoded.len);
    try std.testing.expect(std.math.isFinite(decoded[24_000]));
}

test "ogg round trip: 16 kHz stereo exact length" {
    var file = try makeFile(16_000, 2, 16_000);
    defer file.deinit(alloc);
    const decoded = try readAll(file.items);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000 * 2), decoded.len); // decoded at 48 kHz
    try std.testing.expect(std.math.isFinite(decoded[16_000]));
}

test "ogg PacketReader: positions, trim and duration" {
    var file = try makeFile(48_000, 1, 4800);
    defer file.deinit(alloc);
    var src = ogg.SliceSource.init(file.items);
    var reader = try ogg.PacketReader.init(alloc, src.source(), .{});
    defer reader.deinit();
    try std.testing.expectEqual(@as(u8, 1), reader.head.channels);
    try std.testing.expectEqual(@as(u32, 312), reader.head.pre_skip);
    var expected_start: i64 = -312;
    var count: usize = 0;
    var last_trim: u32 = 0;
    while (try reader.next()) |pkt| {
        try std.testing.expectEqual(expected_start, pkt.start);
        try std.testing.expectEqual(@as(u32, 960), pkt.samples);
        try std.testing.expectEqual(@as(u64, 0), pkt.lost_before);
        expected_start += 960;
        last_trim = pkt.trim_end;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), count);
    // Last packet covers 4488..5448; the stream ends at 4800.
    try std.testing.expectEqual(@as(u32, 648), last_trim);
}

test "ogg Reader: duration without decoding" {
    var file = try makeFile(48_000, 1, 4800);
    defer file.deinit(alloc);
    var src = ogg.SliceSource.init(file.items);
    var reader = try ogg.Reader.init(alloc, src.source(), .{});
    defer reader.deinit();
    try std.testing.expectEqual(@as(?u64, 4800), try reader.duration());
}

fn collectFrom(reader: *ogg.Reader, max_samples: usize) ![]f32 {
    var out = std.ArrayList(f32).empty;
    errdefer out.deinit(alloc);
    const channels = reader.head().channels;
    var chunk: [512]f32 = undefined;
    var total: usize = 0;
    while (total < max_samples) {
        const want: usize = @min(@divTrunc(512, @as(usize, channels)), max_samples - total);
        const n = try reader.read(chunk[0 .. want * channels]);
        if (n == 0) break;
        try out.appendSlice(alloc, chunk[0 .. n * channels]);
        total += n;
    }
    return out.toOwnedSlice(alloc);
}

test "ogg seek matches sequential reading" {
    var file = try makeFile(48_000, 1, 144_000);
    defer file.deinit(alloc);
    const seq = try readAll(file.items);
    defer alloc.free(seq);
    try std.testing.expectEqual(@as(usize, 144_000), seq.len);
    for ([_]u64{ 0, 1, 100, 4799, 4800, 10_000, 48_000, 100_000, 143_999 }) |target| {
        var src = ogg.SliceSource.init(file.items);
        var reader = try ogg.Reader.init(alloc, src.source(), .{});
        defer reader.deinit();
        try reader.seek(target);
        const got = try collectFrom(&reader, 144_000 - @as(usize, @intCast(target)));
        defer alloc.free(got);
        const want_len = 144_000 - @as(usize, @intCast(target));
        try std.testing.expectEqual(want_len, got.len);
        var max_diff: f32 = 0;
        for (got, 0..) |v, i| max_diff = @max(max_diff, @abs(v - seq[@as(usize, @intCast(target)) + i]));
        try std.testing.expect(max_diff <= 0.05);
    }
}

test "ogg: click returns at its sample position" {
    // One impulse at sample 10000 in 48000 samples of silence.
    var enc = try opus.Encoder.init(48_000, 1, .audio);
    defer enc.deinit();
    try enc.setBitrate(64_000);
    const frame: usize = 960;
    const input: usize = 48_000;
    const total_encoded = try enc.trailingSilence(frame, input) + input;
    const pcm = try alloc.alloc(i16, total_encoded);
    defer alloc.free(pcm);
    @memset(pcm, 0);
    pcm[10_000] = 30_000;
    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 65536);
    defer aw.deinit();
    const w = &aw.writer;
    var writer = try ogg.Writer.init(alloc, .{
        .channels = 1,
        .input_sample_rate = 48_000,
        .pre_skip = try enc.preSkip48k(),
        .serial = 9,
    });
    defer writer.deinit();
    try writer.writeHeaders(w);
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    var offset: usize = 0;
    while (offset < total_encoded) : (offset += frame) {
        const pkt = try enc.encode(pcm[offset .. offset + frame], out_buf);
        try writer.writePacket(w, pkt);
    }
    try writer.finish(w, input);
    const decoded = try readAll(aw.writer.buffer[0..aw.writer.end]);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000), decoded.len);
    var peak: usize = 0;
    for (decoded, 0..) |v, i| {
        if (@abs(v) > @abs(decoded[peak])) peak = i;
    }
    try std.testing.expect(@abs(@as(i64, @intCast(peak)) - 10_000) <= 240);
}

test "ogg: truncating the last pages plays up to the last complete page" {
    var file = try makeFile(48_000, 1, 4800);
    defer file.deinit(alloc);
    const full = file.items.len;
    var cut: usize = if (full > 400) full - 400 else 0;
    while (cut < full) : (cut += 1) {
        var src = ogg.SliceSource.init(file.items[0..cut]);
        var reader = ogg.Reader.init(alloc, src.source(), .{}) catch {
            // A cut inside the header pages is a hard error; cuts in
            // the audio part must still play.
            try std.testing.expect(cut < 200);
            continue;
        };
        defer reader.deinit();
        const dur = (try reader.duration()) orelse 0;
        const decoded = try readAll(file.items[0..cut]);
        defer alloc.free(decoded);
        try std.testing.expect(decoded.len <= 4800);
        try std.testing.expectEqual(dur, decoded.len);
    }
}

test "ogg writer: a page at least once per max_page_ms" {
    var enc = try opus.Encoder.init(48_000, 1, .voip);
    defer enc.deinit();
    try enc.setBitrate(24_000);
    const frame: usize = 960;
    const input: usize = 48_000;
    const total_encoded = try enc.trailingSilence(frame, input) + input;
    const pcm = try alloc.alloc(i16, total_encoded);
    defer alloc.free(pcm);
    @memset(pcm, 0);
    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 65536);
    defer aw.deinit();
    const w = &aw.writer;
    var writer = try ogg.Writer.init(alloc, .{
        .channels = 1,
        .input_sample_rate = 48_000,
        .pre_skip = try enc.preSkip48k(),
        .serial = 3,
        .max_page_ms = 250,
    });
    defer writer.deinit();
    try writer.writeHeaders(w);
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    var offset: usize = 0;
    while (offset < total_encoded) : (offset += frame) {
        const pkt = try enc.encode(pcm[offset .. offset + frame], out_buf);
        try writer.writePacket(w, pkt);
    }
    try writer.finish(w, input);
    // Count pages by walking the page headers.
    const data = aw.writer.buffer[0..aw.writer.end];
    var pos: usize = 0;
    var pages: usize = 0;
    while (pos < data.len) : (pages += 1) {
        _ = try pageBody(data, &pos);
    }
    try std.testing.expect(pages >= 6); // 2 header pages + >= 4 audio pages
}
