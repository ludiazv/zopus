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
fn makeFile(rate: u32, channels: u8, input_samples: usize, max_page_ms: u32) !std.ArrayList(u8) {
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
        .max_page_ms = max_page_ms,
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
        var file = try makeFile(48_000, 1, n, 1000);
        defer file.deinit(alloc);
        const decoded = try readAll(file.items);
        defer alloc.free(decoded);
        try std.testing.expectEqual(n, decoded.len);
    }
    var file = try makeFile(48_000, 1, 48_000, 1000);
    defer file.deinit(alloc);
    const decoded = try readAll(file.items);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000), decoded.len);
    try std.testing.expect(std.math.isFinite(decoded[24_000]));
}

test "ogg round trip: 16 kHz stereo exact length" {
    var file = try makeFile(16_000, 2, 16_000, 1000);
    defer file.deinit(alloc);
    const decoded = try readAll(file.items);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000 * 2), decoded.len); // decoded at 48 kHz
    try std.testing.expect(std.math.isFinite(decoded[16_000]));
}

test "ogg PacketReader: positions, trim and duration" {
    var file = try makeFile(48_000, 1, 4800, 1000);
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
    var file = try makeFile(48_000, 1, 4800, 1000);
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
    var file = try makeFile(48_000, 1, 144_000, 1000);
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
    var file = try makeFile(48_000, 1, 4800, 1000);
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

// ---------------------------------------------------------------------
// Hostile input: dropped pages, oversized packets, damage, fuzz,
// allocation-failure injection.
// ---------------------------------------------------------------------

test "ogg: dropped middle page fills with silence, keeps time" {
    var file = try makeFile(48_000, 1, 144_000, 250);
    defer file.deinit(alloc);

    // Walk the pages, remembering the audio pages (all but the two
    // header pages) with their offsets and granules.
    const PageInfo = struct { offset: usize, next: usize, granule: i64 };
    var pages = std.ArrayList(PageInfo).empty;
    defer pages.deinit(alloc);
    {
        var pos: usize = 0;
        while (pos < file.items.len) {
            const start = pos;
            const granule = granuleAt(file.items, start);
            _ = try pageBody(file.items, &pos);
            try pages.append(alloc, .{ .offset = start, .next = pos, .granule = granule });
        }
    }
    try std.testing.expect(pages.items.len >= 6);
    const drop = pages.items[pages.items.len / 2];
    try std.testing.expect(drop.granule > 0);

    // Splice the page out entirely.
    var gapped = std.ArrayList(u8).empty;
    defer gapped.deinit(alloc);
    try gapped.appendSlice(alloc, file.items[0..drop.offset]);
    try gapped.appendSlice(alloc, file.items[drop.next..]);

    // PacketReader reports the gap, positions still increase.
    {
        var src = ogg.SliceSource.init(gapped.items);
        var reader = try ogg.PacketReader.init(alloc, src.source(), .{});
        defer reader.deinit();
        var saw_gap = false;
        var prev_start: ?i64 = null;
        var count: usize = 0;
        while (try reader.next()) |pkt| {
            if (pkt.lost_before > 0) saw_gap = true;
            if (prev_start) |prev| try std.testing.expect(pkt.start > prev);
            prev_start = pkt.start;
            count += 1;
        }
        try std.testing.expect(saw_gap);
        try std.testing.expect(count > 0);
    }

    // Reader plays the whole stream (gap = silence), duration intact.
    {
        var src = ogg.SliceSource.init(gapped.items);
        var reader = try ogg.Reader.init(alloc, src.source(), .{});
        defer reader.deinit();
        try std.testing.expectEqual(@as(?u64, 144_000), try reader.duration());
        const decoded = try readAll(gapped.items);
        defer alloc.free(decoded);
        try std.testing.expectEqual(@as(usize, 144_000), decoded.len);
        // The gap region (audible range of the dropped page) goes
        // quiet: PLC decays from the previous signal, so check the
        // second half of the gap.
        const prev_granule = pages.items[pages.items.len / 2 - 1].granule;
        const lo: usize = @intCast(@max(0, prev_granule - 312));
        const hi: usize = @intCast(@max(0, drop.granule - 312));
        try std.testing.expect(hi > lo);
        var peak_first: f32 = 0;
        var peak_second: f32 = 0;
        for (decoded[lo .. lo + (hi - lo) / 2]) |v| peak_first = @max(peak_first, @abs(v));
        for (decoded[lo + (hi - lo) / 2 .. hi]) |v| peak_second = @max(peak_second, @abs(v));
        // PLC decays from the previous signal; the second half of
        // the gap must be clearly quieter than the first.
        try std.testing.expect(peak_second < peak_first * 0.5);
    }
}

test "ogg: oversized packet on granule -1 pages is skipped" {
    // Build a file by hand with libogg: headers, then a 66000-byte
    // packet (spans several pages, most with no packet ending), then
    // two real packets. The oversized packet must not break reading.
    const c = @import("ogg_c");
    var os: c.ogg_stream_state = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.ogg_stream_init(&os, 55));

    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 131072);
    defer aw.deinit();
    const w = &aw.writer;
    var og: c.ogg_page = undefined;

    const packetin = struct {
        fn run(os_: *c.ogg_stream_state, data: []const u8, granule: i64, bos: bool, eos: bool) !void {
            var pkt: c.ogg_packet = .{
                .packet = @constCast(data.ptr),
                .bytes = @intCast(data.len),
                .b_o_s = if (bos) 1 else 0,
                .e_o_s = if (eos) 1 else 0,
                .granulepos = granule,
                .packetno = 0,
            };
            try std.testing.expectEqual(@as(c_int, 0), c.ogg_stream_packetin(os_, &pkt));
        }
    }.run;
    const flushPages = struct {
        fn run(w_: anytype, os_: *c.ogg_stream_state, og_: *c.ogg_page) !void {
            while (c.ogg_stream_flush(os_, og_) == 1) {
                try w_.writeAll(og_.header[0..@intCast(og_.header_len)]);
                try w_.writeAll(og_.body[0..@intCast(og_.body_len)]);
            }
        }
    }.run;
    const pageoutPages = struct {
        fn run(w_: anytype, os_: *c.ogg_stream_state, og_: *c.ogg_page) !void {
            while (c.ogg_stream_pageout(os_, og_) == 1) {
                try w_.writeAll(og_.header[0..@intCast(og_.header_len)]);
                try w_.writeAll(og_.body[0..@intCast(og_.body_len)]);
            }
        }
    }.run;

    var head: [19]u8 = undefined;
    @memcpy(head[0..8], "OpusHead");
    head[8] = 1;
    head[9] = 1;
    std.mem.writeInt(u16, head[10..12], 312, .little);
    std.mem.writeInt(u32, head[12..16], 48_000, .little);
    std.mem.writeInt(i16, head[16..18], 0, .little);
    head[18] = 0;
    try packetin(&os, &head, 0, true, false);

    var tags = std.ArrayList(u8).empty;
    defer tags.deinit(alloc);
    try tags.appendSlice(alloc, "OpusTags");
    try tags.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 6)));
    try tags.appendSlice(alloc, "manual");
    try tags.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 0)));
    try packetin(&os, tags.items, 0, false, false);
    try flushPages(w, &os, &og);

    // Two real packets (silence, 20 ms each).
    var enc = try opus.Encoder.init(48_000, 1, .voip);
    defer enc.deinit();
    var silence: [960]i16 = undefined;
    @memset(&silence, 0);
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    const real1 = try enc.encode(&silence, out_buf);
    const real1_copy = try alloc.dupe(u8, real1);
    defer alloc.free(real1_copy);
    const real2 = try enc.encode(&silence, out_buf);
    const real2_copy = try alloc.dupe(u8, real2);
    defer alloc.free(real2_copy);

    // Oversized packet: fills several pages, none ending a packet
    // until its own final page (granule 960).
    const big = try alloc.alloc(u8, 66_000);
    defer alloc.free(big);
    @memset(big, 0xFF);
    try packetin(&os, big, 960, false, false);
    try pageoutPages(w, &os, &og);

    try packetin(&os, real1_copy, 1920, false, false);
    try packetin(&os, real2_copy, 312 + 1920, false, true);
    try flushPages(w, &os, &og);
    _ = c.ogg_stream_clear(&os);

    const data = aw.writer.buffer[0..aw.writer.end];
    var src = ogg.SliceSource.init(data);
    var reader = try ogg.PacketReader.init(alloc, src.source(), .{});
    defer reader.deinit();
    var count: usize = 0;
    while (try reader.next()) |pkt| : (count += 1) {
        if (count == 0) {
            try std.testing.expectEqual(@as(i64, -312), pkt.start);
            try std.testing.expectEqual(@as(u32, 960), pkt.samples);
            try std.testing.expectEqualStrings(real1_copy, pkt.data);
        } else {
            try std.testing.expectEqual(@as(i64, 648), pkt.start);
            // The dropped oversized packet is invisible, so the
            // stream anchors at the first kept packet and the EOS
            // granule no longer trims.
            try std.testing.expectEqual(@as(u32, 0), pkt.trim_end);
            try std.testing.expectEqualStrings(real2_copy, pkt.data);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);

    const decoded = try readAll(data);
    defer alloc.free(decoded);
    // Pre-skip (312) dropped: 2 * 960 - 312 samples.
    try std.testing.expectEqual(@as(usize, 1608), decoded.len);
}

test "ogg: random bytes never crash" {
    var seed: u64 = 1;
    while (seed <= 64) : (seed += 1) {
        var rng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15);
        const rand = rng.random();
        const len = rand.intRangeAtMost(usize, 0, 2048);
        const data = try alloc.alloc(u8, len);
        defer alloc.free(data);
        for (data) |*b| b.* = rand.int(u8);
        if (len >= 28 and rand.boolean()) {
            @memcpy(data[0..4], "OggS");
            data[4] = 0;
            data[26] = 1;
            data[27] = 19;
        }
        var src = ogg.SliceSource.init(data);
        if (ogg.PacketReader.init(alloc, src.source(), .{})) |reader| {
            var r = reader;
            defer r.deinit();
            var steps: usize = 0;
            while (steps < 64 and (r.next() catch break) != null) : (steps += 1) {}
        } else |_| {}
        if (ogg.Reader.init(alloc, src.source(), .{})) |reader| {
            var r = reader;
            defer r.deinit();
            var chunk: [256]f32 = undefined;
            var steps: usize = 0;
            while (steps < 64) : (steps += 1) {
                if ((r.read(&chunk) catch break) == 0) break;
            }
        } else |_| {}
    }
}

test "ogg: single-byte damage never crashes" {
    var file = try makeFile(48_000, 1, 4800, 1000);
    defer file.deinit(alloc);
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const dmg = try alloc.dupe(u8, file.items);
        defer alloc.free(dmg);
        dmg[(i * 97 + 13) % dmg.len] ^= @as(u8, @intCast(i % 255)) + 1;
        var src = ogg.SliceSource.init(dmg);
        if (ogg.PacketReader.init(alloc, src.source(), .{})) |reader| {
            var r = reader;
            defer r.deinit();
            var steps: usize = 0;
            while (steps < 64 and (r.next() catch break) != null) : (steps += 1) {}
        } else |_| {}
        if (ogg.Reader.init(alloc, src.source(), .{})) |reader| {
            var r = reader;
            defer r.deinit();
            var chunk: [256]f32 = undefined;
            var steps: usize = 0;
            while (steps < 64) : (steps += 1) {
                if ((r.read(&chunk) catch break) == 0) break;
            }
        } else |_| {}
    }
}

test "ogg: Writer survives allocation failures" {
    var enc = try opus.Encoder.init(48_000, 1, .voip);
    defer enc.deinit();
    const out_buf = try alloc.alloc(u8, opus.max_packet_bytes);
    defer alloc.free(out_buf);
    var silence: [960]i16 = undefined;
    @memset(&silence, 0);
    const pkt_enc = try enc.encode(&silence, out_buf);
    const pkt = try alloc.dupe(u8, pkt_enc);
    defer alloc.free(pkt);

    var succeeded = false;
    var fail_at: usize = 0;
    while (fail_at <= 64 and !succeeded) : (fail_at += 1) {
        var fa = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_at });
        const fa_alloc = fa.allocator();
        var aw = std.Io.Writer.Allocating.initCapacity(fa_alloc, 4096) catch {
            continue; // allocation failure before the writer exists
        };
        defer aw.deinit();
        const w = &aw.writer;
        var writer = ogg.Writer.init(fa_alloc, .{
            .channels = 1,
            .input_sample_rate = 48_000,
            .pre_skip = 312,
            .serial = 5,
            .comments = &.{ "ENCODER=failtest", "TITLE=x" },
        }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer writer.deinit();
        writer.writeHeaders(w) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        writer.writePacket(w, pkt) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        writer.writePacket(w, pkt) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        writer.finish(w, 960) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        succeeded = true; // fully succeeded with this fail_index
    }
    try std.testing.expect(succeeded);
}

test "ogg: Reader survives allocation failures" {
    var file = try makeFile(48_000, 1, 4800, 1000);
    defer file.deinit(alloc);
    var succeeded = false;
    var fail_at: usize = 0;
    while (fail_at <= 64 and !succeeded) : (fail_at += 1) {
        var fa = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_at });
        const fa_alloc = fa.allocator();
        var src = ogg.SliceSource.init(file.items);
        var reader = ogg.Reader.init(fa_alloc, src.source(), .{}) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer reader.deinit();
        var chunk: [512]f32 = undefined;
        var total: usize = 0;
        while (true) {
            const n = reader.read(&chunk) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                break;
            };
            if (n == 0) break;
            total += n;
        }
        if (total == 4800) succeeded = true; // fully read with this fail_index
        // A mid-read OutOfMemory just retries with the next fail_index.
    }
    try std.testing.expect(succeeded);
}

// ---------------------------------------------------------------------
// Interop: external tools, when present. Each sub-check skips (returns
// early) if its tool is not installed; CI installs them on demand.
// ---------------------------------------------------------------------

fn haveTool(io: std.Io, name: []const u8) bool {
    const cmd = std.fmt.allocPrint(alloc, "command -v {s}", .{name}) catch return false;
    defer alloc.free(cmd);
    const res = std.process.run(alloc, io, .{
        .argv = &.{ "sh", "-c", cmd },
    }) catch return false;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    return res.term.success() and res.stdout.len > 0;
}

fn runTool(io: std.Io, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(alloc, io, .{ .argv = argv });
}

test "ogg interop: external tools read zopus files" {
    var io_t = std.Io.Threaded.init(alloc, .{});
    defer std.Io.Threaded.deinit(&io_t);
    const io = std.Io.Threaded.io(&io_t);
    const cwd = std.Io.Dir.cwd();
    const tmp = "zopus_ogg_interop_tmp";
    cwd.createDir(io, tmp, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    defer cwd.deleteTree(io, tmp) catch {};

    var file = try makeFile(48_000, 1, 48_000, 1000);
    defer file.deinit(alloc);
    const in_path = try std.Io.Dir.path.join(alloc, &.{ tmp, "in.opus" });
    defer alloc.free(in_path);
    {
        var f = try cwd.createFile(io, in_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, file.items);
    }

    if (haveTool(io, "opusinfo")) {
        const res = try runTool(io, &.{ "opusinfo", in_path });
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);
        try std.testing.expect(res.term.success());
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Opus") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Duration: 00:00:01") != null);
    }
    if (haveTool(io, "opusdec")) {
        const out_path = try std.Io.Dir.path.join(alloc, &.{ tmp, "out.wav" });
        defer alloc.free(out_path);
        const res = try runTool(io, &.{ "opusdec", in_path, out_path });
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);
        try std.testing.expect(res.term.success());
        const wav = try cwd.readFileAlloc(io, out_path, alloc, .unlimited);
        defer alloc.free(wav);
        try std.testing.expect(wav.len > 44);
    }
    if (haveTool(io, "ffmpeg")) {
        const res = try runTool(io, &.{ "ffmpeg", "-v", "error", "-y", "-i", in_path, "-f", "null", "-" });
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);
        try std.testing.expect(res.term.success());
    }
}

// One second of 440 Hz sine, 16-bit mono 48 kHz WAV.
fn writeSineWav(io: std.Io, cwd: std.Io.Dir, path: []const u8) !void {
    var wav = std.ArrayList(u8).empty;
    defer wav.deinit(alloc);
    try wav.appendSlice(alloc, "RIFF");
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 36 + 48_000 * 2)));
    try wav.appendSlice(alloc, "WAVEfmt ");
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 16)));
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u16, 1)));
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u16, 1)));
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 48_000)));
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 48_000 * 2)));
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u16, 2)));
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u16, 16)));
    try wav.appendSlice(alloc, "data");
    try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(u32, 48_000 * 2)));
    var i: usize = 0;
    while (i < 48_000) : (i += 1) {
        const v: i16 = @intCast(@as(i32, @intFromFloat(@round(0.3 * 32767.0 * @sin(2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i)) / 48_000.0)))));
        try wav.appendSlice(alloc, std.mem.asBytes(&std.mem.nativeToLittle(i16, v)));
    }
    {
        var f = try cwd.createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, wav.items);
    }
}

test "ogg interop: opusenc files are readable" {
    var io_t = std.Io.Threaded.init(alloc, .{});
    defer std.Io.Threaded.deinit(&io_t);
    const io = std.Io.Threaded.io(&io_t);
    const cwd = std.Io.Dir.cwd();
    if (!haveTool(io, "opusenc")) return;
    const tmp = "zopus_ogg_interop_tmp";
    cwd.createDir(io, tmp, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    defer cwd.deleteTree(io, tmp) catch {};

    const wav_path = try std.Io.Dir.path.join(alloc, &.{ tmp, "in.wav" });
    defer alloc.free(wav_path);
    try writeSineWav(io, cwd, wav_path);
    const opus_path = try std.Io.Dir.path.join(alloc, &.{ tmp, "foreign.opus" });
    defer alloc.free(opus_path);
    const res = try runTool(io, &.{ "opusenc", wav_path, opus_path });
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    try std.testing.expect(res.term.success());

    const data = try cwd.readFileAlloc(io, opus_path, alloc, .unlimited);
    defer alloc.free(data);
    const decoded = try readAll(data);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000), decoded.len);
}

test "ogg interop: ffmpeg-generated files are readable" {
    var io_t = std.Io.Threaded.init(alloc, .{});
    defer std.Io.Threaded.deinit(&io_t);
    const io = std.Io.Threaded.io(&io_t);
    const cwd = std.Io.Dir.cwd();
    if (!haveTool(io, "ffmpeg")) return;
    const tmp = "zopus_ogg_interop_tmp";
    cwd.createDir(io, tmp, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    defer cwd.deleteTree(io, tmp) catch {};

    const wav_path = try std.Io.Dir.path.join(alloc, &.{ tmp, "in.wav" });
    defer alloc.free(wav_path);
    try writeSineWav(io, cwd, wav_path);
    const opus_path = try std.Io.Dir.path.join(alloc, &.{ tmp, "ffmpeg.opus" });
    defer alloc.free(opus_path);
    const res = try runTool(io, &.{ "ffmpeg", "-v", "error", "-y", "-c:a", "libopus", "-i", wav_path, opus_path });
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    // ffmpeg without a libopus encoder cannot generate; skip then.
    if (!res.term.success()) return;

    const data = try cwd.readFileAlloc(io, opus_path, alloc, .unlimited);
    defer alloc.free(data);
    const decoded = try readAll(data);
    defer alloc.free(decoded);
    try std.testing.expectEqual(@as(usize, 48_000), decoded.len);
}

/// Offsets of all pages, and the length of the data as the last entry.
fn pageOffsets(data: []const u8) ![]usize {
    var list: std.ArrayList(usize) = .empty;
    errdefer list.deinit(alloc);
    var pos: usize = 0;
    while (pos < data.len) {
        try list.append(alloc, pos);
        _ = try pageBody(data, &pos);
    }
    try list.append(alloc, pos);
    return list.toOwnedSlice(alloc);
}

/// Writes the CRC of a page that a test has changed.
fn fixCrc(page: []u8) void {
    @memset(page[22..26], 0);
    var crc: u32 = 0;
    for (page) |b| {
        crc ^= @as(u32, b) << 24;
        for (0..8) |_| crc = if (crc & 0x8000_0000 != 0) (crc << 1) ^ 0x04c1_1db7 else crc << 1;
    }
    std.mem.writeInt(u32, page[22..26], crc, .little);
}

fn setGranule(page: []u8, granule: i64) void {
    std.mem.writeInt(i64, page[6..14], granule, .little);
    fixCrc(page);
}

test "ogg writer: finish accepts every length that trailingSilence allows" {
    // Two frames of lengths: some end exactly where the held packet ends.
    for (0..640) |n| {
        var file = try makeFile(16_000, 1, n, 1000);
        defer file.deinit(alloc);
        const pcm = try readAll(file.items);
        defer alloc.free(pcm);
        try std.testing.expectEqual(n * 3, pcm.len);
    }
}

test "ogg: a lost or damaged page near the end keeps the length" {
    var file = try makeFile(16_000, 1, 16_000 * 6, 1000);
    defer file.deinit(alloc);
    const pages = try pageOffsets(file.items);
    defer alloc.free(pages);
    const count = pages.len - 1;
    const full = 48_000 * 6;
    // From the second audio page to the last page but one.
    for (3..count - 1) |k| {
        const removed = try std.mem.concat(alloc, u8, &.{ file.items[0..pages[k]], file.items[pages[k + 1]..] });
        defer alloc.free(removed);
        const a = try readAll(removed);
        defer alloc.free(a);
        try std.testing.expectEqual(full, a.len);

        const damaged = try alloc.dupe(u8, file.items);
        defer alloc.free(damaged);
        damaged[pages[k + 1] - 10] ^= 0x55; // in the page's body
        const b = try readAll(damaged);
        defer alloc.free(b);
        try std.testing.expectEqual(full, b.len);
    }
}

test "ogg: a huge granule position is an error, not a crash" {
    for ([_]i64{ std.math.maxInt(i64), std.math.maxInt(i64) - 1000, std.math.minInt(i64) }) |granule| {
        for (2..5) |k| {
            var file = try makeFile(16_000, 1, 16_000 * 3, 1000);
            defer file.deinit(alloc);
            const pages = try pageOffsets(file.items);
            defer alloc.free(pages);
            setGranule(file.items[pages[k]..pages[k + 1]], granule);
            var src = ogg.SliceSource.init(file.items);
            var r = try ogg.PacketReader.init(alloc, src.source(), .{});
            defer r.deinit();
            while (r.next() catch |err| blk: {
                try std.testing.expectEqual(error.InvalidPacket, err);
                break :blk null;
            }) |_| {}
        }
    }
    // duration(): the damaged last page is passed over.
    var file = try makeFile(16_000, 1, 16_000 * 3, 1000);
    defer file.deinit(alloc);
    const pages = try pageOffsets(file.items);
    defer alloc.free(pages);
    const last = pages.len - 2;
    setGranule(file.items[pages[2]..pages[3]], 5);
    setGranule(file.items[pages[last]..pages[last + 1]], std.math.maxInt(i64));
    var src = ogg.SliceSource.init(file.items);
    var r = try ogg.Reader.init(alloc, src.source(), .{});
    defer r.deinit();
    try std.testing.expect((try r.duration()).? < 48_000 * 5);
}

test "ogg: tags with a wrong comment count do not leak" {
    var aw = try std.Io.Writer.Allocating.initCapacity(alloc, 4096);
    defer aw.deinit();
    var writer = try ogg.Writer.init(alloc, .{
        .channels = 1,
        .input_sample_rate = 48_000,
        .pre_skip = 312,
        .serial = 1,
        .comments = &.{ "ENCODER=test", "TITLE=x" },
    });
    defer writer.deinit();
    try writer.writeHeaders(&aw.writer);
    const data = aw.written();
    const pages = try pageOffsets(data);
    defer alloc.free(pages);
    const page = data[pages[1]..pages[2]];
    const body = page[27 + @as(usize, page[26]) ..];
    const count = body[12 + std.mem.readInt(u32, body[8..12], .little) ..][0..4];
    std.mem.writeInt(u32, count, std.mem.readInt(u32, count, .little) + 1, .little);
    fixCrc(page);
    var src = ogg.SliceSource.init(data);
    var r = try ogg.PacketReader.init(alloc, src.source(), .{});
    defer r.deinit(); // the testing allocator reports leaks
    try std.testing.expectEqual(2, r.tags.comments.len);
}

test "ogg PacketReader: memory does not grow with the length of the file" {
    var file = try makeFile(16_000, 1, 16_000 * 60, 1000);
    defer file.deinit(alloc);
    var src = ogg.SliceSource.init(file.items);
    var r = try ogg.PacketReader.init(alloc, src.source(), .{});
    defer r.deinit();
    while (try r.next()) |_| try std.testing.expect(r.audio_queue.items.len <= 60);
}

test "ogg Reader: duration finds the last page at every distance from the end" {
    var file = try makeFile(16_000, 1, 16_000 * 3, 1000);
    defer file.deinit(alloc);
    const pages = try pageOffsets(file.items);
    defer alloc.free(pages);
    const last = pages[pages.len - 2];
    // Bytes that are no page follow, so that the last page starts around
    // the border of the 64 kB blocks that duration() reads.
    for (0..40) |i| {
        const size = last + 65536 - 30 + i;
        const data = try alloc.alloc(u8, size);
        defer alloc.free(data);
        @memset(data, 0);
        @memcpy(data[0..file.items.len], file.items);
        var src = ogg.SliceSource.init(data);
        var r = try ogg.Reader.init(alloc, src.source(), .{});
        defer r.deinit();
        try std.testing.expectEqual(48_000 * 3, (try r.duration()).?);
    }
}

test "ogg Reader: a stream whose positions do not start at 0" {
    var file = try makeFile(16_000, 1, 16_000 * 5, 1000);
    defer file.deinit(alloc);
    const whole = try readAll(file.items);
    defer alloc.free(whole);
    const pages = try pageOffsets(file.items);
    defer alloc.free(pages);
    for (2..pages.len - 1) |k| setGranule(file.items[pages[k]..pages[k + 1]], granuleAt(file.items, pages[k]) + 1_000_000);
    const pcm = try readAll(file.items);
    defer alloc.free(pcm);
    try std.testing.expectEqualSlices(f32, whole, pcm);
    var src = ogg.SliceSource.init(file.items);
    var r = try ogg.Reader.init(alloc, src.source(), .{});
    defer r.deinit();
    try std.testing.expectEqual(48_000 * 5, (try r.duration()).?);
    for ([_]usize{ 100_000, 200_000, 239_000 }) |at| {
        try r.seek(at);
        var out: [960]f32 = undefined;
        try std.testing.expectEqual(960, try r.read(&out));
        for (out, whole[at..][0..960]) |x, y| try std.testing.expectApproxEqAbs(y, x, 0.01);
    }
}

test "ogg Reader: junk before the audio does not move the seek target" {
    var file = try makeFile(16_000, 1, 16_000 * 5, 1000);
    defer file.deinit(alloc);
    const whole = try readAll(file.items);
    defer alloc.free(whole);
    const pages = try pageOffsets(file.items);
    defer alloc.free(pages);
    const junk: [3000]u8 = @splat(0);
    const data = try std.mem.concat(alloc, u8, &.{ file.items[0..pages[2]], &junk, file.items[pages[2]..] });
    defer alloc.free(data);
    var src = ogg.SliceSource.init(data);
    var r = try ogg.Reader.init(alloc, src.source(), .{});
    defer r.deinit();
    for ([_]usize{ 0, 100_000, 200_000 }) |at| {
        try r.seek(at);
        try std.testing.expectEqual(pages[2] + junk.len, r.pr.first_audio_offset.?);
        var out: [960]f32 = undefined;
        try std.testing.expectEqual(960, try r.read(&out));
        for (out, whole[at..][0..960]) |x, y| try std.testing.expectApproxEqAbs(y, x, 0.01);
    }
}
