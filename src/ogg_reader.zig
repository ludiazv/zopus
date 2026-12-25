//! Ogg/Opus reader: sources, the packet layer (`PacketReader`) and the
//! decoding reader (`Reader`).
//!
//! Framing/CRC work is done by the vendored libogg (`ogg_c`); only
//! page-level bookkeeping (positions, gaps, trimming) lives here. No
//! libogg type appears in any public signature.

const std = @import("std");
const opus = @import("opus");
const c = @import("ogg_c");

pub const Error = error{
    BadArg,
    InvalidState,
    InvalidPacket,
    NotOgg,
    NoOpus,
    UnsupportedVersion,
    UnsupportedChannelLayout,
    ReadError,
    OutOfMemory,
};

pub const Source = struct {
    ctx: *anyopaque,
    size: u64,
    /// Fills `buf` from `offset`. Returns the number of bytes read;
    /// 0 means end of input (only valid when `offset >= size`).
    /// Any failure is an error, never a 0: a disk fault must not look
    /// like a shorter recording.
    readAt: *const fn (ctx: *anyopaque, buf: []u8, offset: u64) anyerror!usize,
};

/// Caller-kept file source: the caller opens and closes the file.
/// `init` reads the size once; `source()` exposes the fixed-size
/// `Source`. Non-regular files (pipes, devices) are an error.
pub const FileSource = struct {
    io: std.Io,
    file: std.Io.File,
    size: u64,

    pub fn init(io: std.Io, file: std.Io.File) !FileSource {
        const st = try file.stat(io);
        if (st.kind != .file) return error.NotAFile;
        return .{ .io = io, .file = file, .size = st.size };
    }

    pub fn source(self: *FileSource) Source {
        return .{ .ctx = self, .size = self.size, .readAt = readAt };
    }

    fn readAt(ctx: *anyopaque, buf: []u8, offset: u64) anyerror!usize {
        const self: *FileSource = @ptrCast(@alignCast(ctx));
        if (offset >= self.size) return 0;
        const want = @min(buf.len, self.size - offset);
        const n = try self.file.readPositional(self.io, &.{buf[0..want]}, offset);
        if (n == 0) return error.UnexpectedEndOfFile;
        return n;
    }
};

/// In-memory source over a byte slice.
pub const SliceSource = struct {
    data: []const u8,

    pub fn init(data: []const u8) SliceSource {
        return .{ .data = data };
    }

    pub fn source(self: *SliceSource) Source {
        return .{ .ctx = self, .size = self.data.len, .readAt = readAt };
    }

    fn readAt(ctx: *anyopaque, buf: []u8, offset: u64) anyerror!usize {
        const self: *SliceSource = @ptrCast(@alignCast(ctx));
        if (offset >= self.data.len) return 0;
        const avail = self.data.len - @as(usize, @intCast(offset));
        const n = @min(buf.len, avail);
        const off: usize = @intCast(offset);
        @memcpy(buf[0..n], self.data[off .. off + n]);
        return n;
    }
};

pub const Head = struct {
    channels: u8,
    pre_skip: u32,
    input_sample_rate: u32,
    output_gain: i16,
};

pub const Tags = struct {
    vendor: []const u8 = "",
    comments: [][]const u8 = &.{},
};

/// One audio packet with its position in the stream.
/// `data` is valid until the next call. Positions are in 48 kHz
/// samples; `start` is negative during the pre-skip, and the packet's
/// audible end is `start + samples - trim_end`.
pub const Packet = struct {
    data: []const u8,
    start: i64,
    samples: u32,
    trim_end: u32 = 0,
    lost_before: u64 = 0,
};

const SYNC_BUFFER: usize = 8192;
const MAX_HEADER_PAGE: usize = 1 << 20; // skip oversized header pages (cover art)
const MAX_PACKET: usize = opus.max_packet_bytes;
const MAX_GRANULE: i64 = std.math.maxInt(i64) / 4; // leaves room for the position arithmetic

const RawPacket = struct {
    data: []u8, // owned
    samples: u32,
};

pub const PacketReader = struct {
    alloc: std.mem.Allocator,
    source: Source,
    sync: c.ogg_sync_state,
    stream: c.ogg_stream_state,
    serial: c_int = 0,
    head: Head = undefined,
    tags: Tags = .{},
    first_audio_offset: ?u64 = null,

    offset: u64 = 0, // next sequential byte to fetch from the source
    buffered: u64 = 0, // bytes fetched but not yet consumed by pageout
    eof: bool = false,
    audio_queue: std.ArrayList(Packet) = .empty,
    audio_queue_front: usize = 0,
    unresolved: std.ArrayList(RawPacket) = .empty,
    next_start_granule: ?i64 = null,
    origin_granule: ?i64 = null,
    seen_eos: bool = false,
    last_page_offset: u64 = 0,

    pub const Options = struct {};

    pub fn init(alloc: std.mem.Allocator, source: Source, options: Options) Error!PacketReader {
        _ = options;
        var self: PacketReader = .{
            .alloc = alloc,
            .source = source,
            .sync = std.mem.zeroes(c.ogg_sync_state),
            .stream = std.mem.zeroes(c.ogg_stream_state),
        };
        errdefer self.deinitPartial();
        if (c.ogg_sync_init(&self.sync) != 0) return Error.OutOfMemory;

        // First page: must be a valid Ogg page carrying OpusHead.
        const first = (try self.nextPage()) orelse return Error.NotOgg;
        self.serial = c.ogg_page_serialno(&first);
        if (c.ogg_stream_init(&self.stream, self.serial) != 0) return Error.OutOfMemory;

        var head_done = false;
        var tags_done = false;
        var page = first;
        var have_page = true;
        while (!head_done or !tags_done) {
            if (!have_page) {
                page = (try self.nextPage()) orelse {
                    if (!head_done) return Error.NotOgg;
                    // No tags page (or EOF): accept, audio follows.
                    tags_done = true;
                    break;
                };
            }
            have_page = false;
            if (!self.feedPage(&page)) {
                // Oversized page skipped (e.g. cover art): move on.
                if (head_done) {
                    tags_done = true; // tags unavailable; audio follows
                    break;
                }
                return Error.NotOgg;
            }
            var pkt: c.ogg_packet = undefined;
            var done_page = false;
            while (c.ogg_stream_packetout(&self.stream, &pkt) == 1) {
                if (!head_done) {
                    if (!std.mem.startsWith(u8, pktBytes(&pkt), "OpusHead")) return Error.NoOpus;
                    try self.parseHead(pktBytes(&pkt));
                    head_done = true;
                } else if (!tags_done) {
                    if (std.mem.startsWith(u8, pktBytes(&pkt), "OpusTags")) {
                        try self.parseTags(pktBytes(&pkt));
                        tags_done = true;
                    } else {
                        // Audio already on this page (non-standard
                        // layout): treat it as an audio packet.
                        if (self.first_audio_offset == null) self.first_audio_offset = self.last_page_offset;
                        if (try self.collectOne(&pkt)) |raw| {
                            try self.resolveAudio(&.{raw}, c.ogg_page_granulepos(&page), c.ogg_page_eos(&page) != 0);
                        }
                        done_page = true;
                        break;
                    }
                }
            }
            if (done_page) break;
        }
        return self;
    }

    fn deinitPartial(self: *PacketReader) void {
        // Both are safe on a zeroed state.
        _ = c.ogg_stream_clear(&self.stream);
        _ = c.ogg_sync_clear(&self.sync);
        for (self.audio_queue.items) |p| self.alloc.free(p.data);
        self.audio_queue.deinit(self.alloc);
        for (self.unresolved.items) |r| self.alloc.free(r.data);
        self.unresolved.deinit(self.alloc);
        if (self.tags.vendor.len > 0) self.alloc.free(self.tags.vendor);
        for (self.tags.comments) |comment| self.alloc.free(comment);
        if (self.tags.comments.len > 0) self.alloc.free(self.tags.comments);
    }

    pub fn deinit(self: *PacketReader) void {
        self.deinitPartial();
    }

    fn clearQueue(self: *PacketReader) void {
        for (self.audio_queue.items) |p| self.alloc.free(p.data);
        self.audio_queue.clearRetainingCapacity();
        self.audio_queue_front = 0;
    }

    /// Loads pages until the queue holds a packet, the stream ends,
    /// or an error occurs. Returns true if a packet is queued.
    fn loadPages(self: *PacketReader) Error!bool {
        while (self.audio_queue_front >= self.audio_queue.items.len) {
            self.clearQueue(); // every packet was handed out
            if (self.seen_eos or self.eof) return false;
            var page = (try self.nextPage()) orelse {
                self.eof = true;
                return false;
            };
            if (self.first_audio_offset == null) self.first_audio_offset = self.last_page_offset;
            if (!self.feedPage(&page)) continue;
            try self.collectAndResolve(page);
        }
        return true;
    }

    /// Loads until the stream origin is known (used by `Reader.seek`).
    pub fn prime(self: *PacketReader) Error!void {
        while (self.origin_granule == null and !self.eof and !self.seen_eos) {
            if (!try self.loadPages()) break;
        }
    }

    /// Next audio packet, or null at the (possibly unfinished) end of
    /// the stream. Read errors are errors, never null.
    pub fn next(self: *PacketReader) Error!?Packet {
        if (!try self.loadPages()) return null;
        const pkt = self.audio_queue.items[self.audio_queue_front];
        self.audio_queue_front += 1;
        return pkt;
    }

    /// Jumps to the page at `offset` (used by `Reader.seek`).
    /// Header state and the stream origin are kept.
    pub fn jumpToOffset(self: *PacketReader, offset: u64) Error!void {
        self.offset = offset;
        self.eof = false;
        self.seen_eos = false;
        self.clearQueue();
        for (self.unresolved.items) |r| self.alloc.free(r.data);
        self.unresolved.clearRetainingCapacity();
        self.next_start_granule = null;
        self.buffered = 0;
        _ = c.ogg_sync_reset(&self.sync);
        if (c.ogg_stream_reset(&self.stream) != 0) return Error.OutOfMemory;
    }

    fn nextPage(self: *PacketReader) Error!?c.ogg_page {
        while (true) {
            var og: c.ogg_page = undefined;
            const len = c.ogg_sync_pageseek(&self.sync, &og);
            if (len > 0) {
                self.last_page_offset = self.offset - self.buffered;
                self.buffered -= @intCast(len);
                return og;
            }
            if (len < 0) { // skipped bytes that are no page
                self.buffered -= @intCast(-len);
                continue;
            }
            if (self.eof) return null;
            const ptr = c.ogg_sync_buffer(&self.sync, @intCast(SYNC_BUFFER)) orelse return Error.OutOfMemory;
            const n = self.source.readAt(self.source.ctx, ptr[0..SYNC_BUFFER], self.offset) catch return Error.ReadError;
            if (n == 0) {
                self.eof = true;
                return null;
            }
            self.offset += n;
            self.buffered += n;
            _ = c.ogg_sync_wrote(&self.sync, @intCast(n));
        }
    }

    fn feedPage(self: *PacketReader, page: *c.ogg_page) bool {
        if (page.body_len > MAX_HEADER_PAGE) return false;
        if (c.ogg_stream_pagein(&self.stream, page) < 0) return false;
        return true;
    }

    fn collectAndResolve(self: *PacketReader, page: c.ogg_page) Error!void {
        var packets: std.ArrayList(RawPacket) = .empty;
        var owned = true;
        defer {
            if (owned) for (packets.items) |raw| self.alloc.free(raw.data);
            packets.deinit(self.alloc);
        }
        var pkt: c.ogg_packet = undefined;
        while (true) {
            const status = c.ogg_stream_packetout(&self.stream, &pkt);
            if (status == 0) break;
            // A hole, reported once: the packets behind it follow, and the
            // granule arithmetic reports the loss via lost_before.
            if (status < 0) continue;
            try packets.ensureUnusedCapacity(self.alloc, 1);
            if (try self.collectOne(&pkt)) |raw| packets.appendAssumeCapacity(raw);
        }
        owned = false; // resolveAudio owns the data now, also when it fails
        try self.resolveAudio(packets.items, c.ogg_page_granulepos(&page), c.ogg_page_eos(&page) != 0);
    }

    fn collectOne(self: *PacketReader, pkt: *c.ogg_packet) Error!?RawPacket {
        if (pkt.bytes <= 0 or pkt.bytes > MAX_PACKET) return null;
        const data = pkt.packet[0..@intCast(pkt.bytes)];
        const samples = opus.packetSamples(data, 48_000) catch return null;
        const owned = try self.alloc.dupe(u8, data);
        return .{ .data = owned, .samples = samples };
    }

    /// Places `new_packets` (with any packets held from earlier
    /// granule-(-1) pages) using the page's granule.
    fn resolveAudio(self: *PacketReader, new_packets: []const RawPacket, granule: i64, eos: bool) Error!void {
        var all: std.ArrayList(RawPacket) = .empty;
        defer all.deinit(self.alloc);
        // RawPacket data is owned here: on any error before the
        // packets reach the queue (or `unresolved`), free it.
        var handed_off = false;
        defer if (!handed_off) {
            for (all.items) |r| self.alloc.free(r.data);
        };
        try all.appendSlice(self.alloc, self.unresolved.items);
        self.unresolved.clearRetainingCapacity();
        // If copying `new_packets` fails, they are still owned by
        // the caller list: free them here instead of in `all`.
        var new_consumed = false;
        defer if (!new_consumed and !handed_off) {
            for (new_packets) |r| self.alloc.free(r.data);
        };
        try all.appendSlice(self.alloc, new_packets);
        new_consumed = true;
        if (all.items.len == 0) return; // nothing owned
        // -1 is the only valid negative granule (no packet ends
        // on this page); anything else is corrupt.
        if (granule > MAX_GRANULE or granule < -1) return Error.InvalidPacket;

        var starts: std.ArrayList(i64) = .empty;
        defer starts.deinit(self.alloc);

        if (granule < 0) {
            // No packet ends on this page: hold until a real granule.
            try self.unresolved.appendSlice(self.alloc, all.items);
            handed_off = true; // ownership moved to `unresolved`
            return;
        }

        var lost_before: u64 = 0;
        if (eos) {
            // The EOS granule is already trimmed: count forwards from
            // the previous page's end.
            var total: u64 = 0;
            for (all.items) |r| total += r.samples;
            // Forward from the previous page's end; on the first audio
            // page the first packet starts at decoded count 0.
            var base: i64 = self.next_start_granule orelse 0;
            const short = granule - (base + @as(i64, @intCast(total)));
            if (short > 0) {
                if (self.next_start_granule == null) {
                    // First page of the stream, or the target of a jump.
                    base += short;
                } else {
                    // Packets are missing before this page. The granule is
                    // trimmed, so the loss is rounded up to whole packets.
                    const frame: i64 = all.items[0].samples;
                    const lost = @divFloor(short + frame - 1, frame) * frame;
                    lost_before = @intCast(lost);
                    base += lost;
                }
            }
            var pos = base;
            for (all.items) |r| {
                try starts.append(self.alloc, pos);
                pos += @as(i64, @intCast(r.samples));
            }
            if (self.origin_granule == null) self.origin_granule = base;
            var trim: u32 = 0;
            const end_untrimmed = base + @as(i64, @intCast(total));
            if (end_untrimmed > granule) trim = @intCast(end_untrimmed - granule);
            if (trim > all.items[all.items.len - 1].samples) trim = all.items[all.items.len - 1].samples;
            handed_off = true; // pushResolved owns the data now
            try self.pushResolved(all.items, starts.items, lost_before, trim);
            self.next_start_granule = granule;
            self.seen_eos = true;
            return;
        }

        // Count backwards from the page granule.
        var pos = granule;
        var idx = all.items.len;
        while (idx > 0) {
            idx -= 1;
            pos -= @as(i64, @intCast(all.items[idx].samples));
            try starts.append(self.alloc, pos);
        }
        std.mem.reverse(i64, starts.items);
        if (self.origin_granule == null) self.origin_granule = starts.items[0];
        if (self.next_start_granule) |prev| {
            if (starts.items[0] > prev) lost_before = @intCast(starts.items[0] - prev);
        }
        handed_off = true; // pushResolved owns the data now
        try self.pushResolved(all.items, starts.items, lost_before, 0);
        self.next_start_granule = granule;
    }

    fn pushResolved(self: *PacketReader, raws: []RawPacket, starts: []i64, lost_before: u64, trim: u32) Error!void {
        const origin = self.origin_granule.?;
        var built: std.ArrayList(Packet) = .empty;
        errdefer {
            for (built.items) |pkt| self.alloc.free(pkt.data);
            for (raws[built.items.len..]) |r| self.alloc.free(r.data);
            built.deinit(self.alloc);
        }
        for (raws, starts, 0..) |raw, start_granule, i| {
            try built.append(self.alloc, .{
                .data = raw.data,
                .start = start_granule - origin - @as(i64, self.head.pre_skip),
                .samples = raw.samples,
                .trim_end = if (i == raws.len - 1) trim else 0,
                .lost_before = if (i == 0) lost_before else 0,
            });
        }
        try self.audio_queue.appendSlice(self.alloc, built.items);
        built.deinit(self.alloc); // ownership moved to the queue
    }

    fn parseHead(self: *PacketReader, data: []const u8) Error!void {
        if (data.len < 19) return Error.InvalidPacket;
        if (data[8] != 1) return Error.UnsupportedVersion;
        if (data[9] != 1 and data[9] != 2) return Error.UnsupportedChannelLayout;
        if (data[18] != 0 and data[18] != 1) return Error.UnsupportedChannelLayout;
        self.head = .{
            .channels = data[9],
            .pre_skip = std.mem.readInt(u16, data[10..12], .little),
            .input_sample_rate = std.mem.readInt(u32, data[12..16], .little),
            .output_gain = std.mem.readInt(i16, data[16..18], .little),
        };
    }

    fn parseTags(self: *PacketReader, data: []const u8) Error!void {
        if (data.len > MAX_HEADER_PAGE or data.len < 12) return;
        var pos: usize = 8;
        const vendor_len = readU32(data, pos);
        pos += 4;
        if (pos + vendor_len > data.len) return;
        self.tags.vendor = try self.alloc.dupe(u8, data[pos .. pos + vendor_len]);
        pos += vendor_len;
        if (pos + 4 > data.len) return;
        const count = readU32(data, pos);
        pos += 4;
        var comments = std.ArrayList([]const u8).empty;
        errdefer {
            for (comments.items) |comment| self.alloc.free(comment);
            comments.deinit(self.alloc);
        }
        for (0..count) |_| {
            if (pos + 4 > data.len) break;
            const len = readU32(data, pos);
            pos += 4;
            if (pos + len > data.len) break;
            try comments.ensureUnusedCapacity(self.alloc, 1);
            comments.appendAssumeCapacity(try self.alloc.dupe(u8, data[pos .. pos + len]));
            pos += len;
        }
        self.tags.comments = try comments.toOwnedSlice(self.alloc);
    }
};

const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(10000);
    var table: [256]u32 = undefined;
    for (0..256) |i| {
        var crc: u32 = @as(u32, @intCast(i)) << 24;
        for (0..8) |_| {
            crc = if (crc & 0x8000_0000 != 0) (crc << 1) ^ 0x04c1_1db7 else crc << 1;
        }
        table[i] = crc;
    }
    break :blk table;
};

/// Ogg page CRC (polynomial 0x04c11db7, initial 0, no final xor).
fn oggCrc(crc0: u32, data: []const u8) u32 {
    var crc = crc0;
    for (data) |b| crc = (crc << 8) ^ crc_table[@as(usize, @intCast((crc >> 24) ^ b))];
    return crc;
}

fn readI64(data: []const u8, pos: usize) i64 {
    var v: i64 = 0;
    for (0..8) |i| v |= @as(i64, data[pos + i]) << @as(u6, @intCast(i * 8));
    return v;
}

fn readU32(data: []const u8, pos: usize) u32 {
    return @as(u32, data[pos]) | (@as(u32, data[pos + 1]) << 8) |
        (@as(u32, data[pos + 2]) << 16) | (@as(u32, data[pos + 3]) << 24);
}

fn pktBytes(pkt: *c.ogg_packet) []const u8 {
    return pkt.packet[0..@intCast(pkt.bytes)];
}

/// Decoding reader over `PacketReader`: interleaved `f32` at 48 kHz,
/// pre-skip dropped, end trimmed, gaps filled with silence so later
/// sound keeps its time.
pub const Reader = struct {
    alloc: std.mem.Allocator,
    pr: PacketReader,
    dec: opus.Decoder,
    channels: u8,
    pending: []f32,
    pending_idx: usize = 0, // samples consumed from `pending`
    pending_len: usize = 0, // samples per channel in `pending`
    pending_pos: i64 = 0, // audible position of pending[0]
    held: ?Packet = null, // packet waiting behind a gap fill
    gap_left: i64 = 0,
    gap_next_pos: i64 = 0,
    skip_until: i64 = 0, // drop samples below this position (seek)
    page_index: ?[]PageEntry = null,

    pub const Options = struct {};

    pub fn init(alloc: std.mem.Allocator, source: Source, options: Options) Error!Reader {
        _ = options;
        var pr = try PacketReader.init(alloc, source, .{});
        errdefer pr.deinit();
        var dec = opus.Decoder.init(48_000, pr.head.channels) catch |err| return mapOpusError(err);
        errdefer dec.deinit();
        if (pr.head.output_gain != 0) {
            dec.setGain(pr.head.output_gain) catch |err| return mapOpusError(err);
        }
        const pending = alloc.alloc(f32, opus.Decoder.max_frame_samples * pr.head.channels) catch return Error.OutOfMemory;
        return .{
            .alloc = alloc,
            .pr = pr,
            .dec = dec,
            .channels = pr.head.channels,
            .pending = pending,
        };
    }

    pub fn deinit(self: *Reader) void {
        self.dec.deinit();
        self.alloc.free(self.pending);
        if (self.page_index) |index| self.alloc.free(index);
        self.pr.deinit();
    }

    pub fn head(self: *const Reader) Head {
        return self.pr.head;
    }

    pub fn tags(self: *const Reader) Tags {
        return self.pr.tags;
    }

    /// Decodes into interleaved f32 at 48 kHz. Returns samples per
    /// channel written (the caller should pass a multiple of
    /// `channels` elements), or 0 at the end of the stream. Gaps
    /// are filled with silence; the pre-skip is dropped and the
    /// final packet is trimmed at the stream end.
    pub fn read(self: *Reader, pcm: []f32) Error!usize {
        const channels: usize = self.channels;
        if (pcm.len % channels != 0) return Error.BadArg;
        var written: usize = 0;
        while (written < pcm.len / channels) {
            if (self.pending_idx >= self.pending_len) {
                if (!try self.fillPending()) break;
            }
            const pos = self.pending_pos + @as(i64, @intCast(self.pending_idx));
            if (pos < self.skip_until) {
                self.pending_idx += 1;
                continue;
            }
            const n: usize = @min(pcm.len / channels - written, self.pending_len - self.pending_idx);
            @memcpy(
                pcm[written * channels .. (written + n) * channels],
                self.pending[self.pending_idx * channels .. (self.pending_idx + n) * channels],
            );
            self.pending_idx += n;
            written += n;
        }
        return written;
    }

    fn fillPending(self: *Reader) Error!bool {
        if (self.pending_idx < self.pending_len) return true;
        if (self.gap_left > 0) {
            const gap_len: usize = @min(960, @as(usize, @intCast(self.gap_left)));
            const n = self.dec.concealFloat(self.pending) catch |err| return mapOpusError(err);
            self.pending_len = @min(n, gap_len);
            self.pending_idx = 0;
            self.pending_pos = self.gap_next_pos;
            self.gap_next_pos += @as(i64, @intCast(self.pending_len));
            self.gap_left -= @as(i64, @intCast(self.pending_len));
            return true;
        }
        if (self.held) |pkt| {
            self.held = null;
            try self.decodePacket(pkt);
            return true;
        }
        const pkt = (try self.pr.next()) orelse return false;
        if (pkt.lost_before > 0) {
            self.held = pkt;
            self.gap_left = @as(i64, @intCast(pkt.lost_before));
            self.gap_next_pos = pkt.start - @as(i64, @intCast(pkt.lost_before));
            return self.fillPending();
        }
        try self.decodePacket(pkt);
        return true;
    }

    fn decodePacket(self: *Reader, pkt: Packet) Error!void {
        const decoded = self.dec.decodeFloat(pkt.data, self.pending) catch |err| return mapOpusError(err);
        self.pending_len = @min(decoded, @as(usize, @intCast(pkt.samples - pkt.trim_end)));
        self.pending_idx = 0;
        self.pending_pos = pkt.start;
    }

    /// Length of the stream in 48 kHz samples, without decoding:
    /// the last granule position (matching this stream's serial)
    /// minus the pre-skip, searched from the end of the file.
    /// Null if no page with a granule position is found.
    pub fn duration(self: *Reader) Error!?u64 {
        try self.pr.prime();
        // The granule position of audible sample 0.
        const first = (self.pr.origin_granule orelse 0) + self.pr.head.pre_skip;
        const scratch = try self.alloc.alloc(u8, 65536);
        defer self.alloc.free(scratch);
        var end: u64 = self.pr.source.size;
        while (end > 0) {
            const chunk_len: usize = @intCast(@min(@as(u64, 65536), end));
            const start = end - chunk_len;
            var filled: usize = 0;
            while (filled < chunk_len) {
                const n = self.pr.source.readAt(self.pr.source.ctx, scratch[filled..chunk_len], start + filled) catch return Error.ReadError;
                if (n == 0) return Error.ReadError;
                filled += n;
            }
            var i = chunk_len;
            while (i > 0) {
                i -= 1;
                if (std.mem.startsWith(u8, scratch[i..], "OggS")) {
                    if (try self.probePage(start + @as(u64, @intCast(i)))) |page| {
                        if (page.serial == self.pr.serial and page.granule >= 0 and page.granule <= MAX_GRANULE) {
                            return @intCast(@max(0, page.granule - first));
                        }
                    }
                }
            }
            if (start == 0) break;
            end = start + 3; // "OggS" may lie across the border
        }
        return null;
    }

    pub fn seek(self: *Reader, sample: u64) Error!void {
        try self.pr.prime();
        self.dec.reset() catch |err| return mapOpusError(err);
        self.pending_idx = 0;
        self.pending_len = 0;
        self.held = null;
        self.gap_left = 0;
        self.skip_until = @intCast(sample);

        if (sample == 0) {
            if (self.pr.first_audio_offset) |offset| try self.pr.jumpToOffset(offset);
            return;
        }
        const entries = try self.buildPageIndex();
        const first = (self.pr.origin_granule orelse 0) + self.pr.head.pre_skip;
        const runup: i64 = first + @as(i64, @intCast(sample)) - 3840;
        var target: ?u64 = self.pr.first_audio_offset;
        for (entries) |entry| {
            if (entry.granule > first and entry.granule <= runup) target = entry.offset;
        }
        if (target) |offset| try self.pr.jumpToOffset(offset);
    }

    const PageEntry = struct {
        offset: u64,
        granule: i64,
    };

    fn buildPageIndex(self: *Reader) Error![]PageEntry {
        if (self.page_index) |index| return index;
        const first = self.pr.first_audio_offset orelse return Error.BadArg;
        var entries = std.ArrayList(PageEntry).empty;
        errdefer entries.deinit(self.alloc);
        var offset = first;
        while (true) {
            const entry = (try self.probePage(offset)) orelse break;
            if (entry.serial == self.pr.serial) try entries.append(self.alloc, .{ .offset = entry.offset, .granule = entry.granule });
            if (entry.next <= offset) break;
            offset = entry.next;
        }
        self.page_index = try entries.toOwnedSlice(self.alloc);
        return self.page_index.?;
    }

    fn probePage(self: *Reader, offset: u64) Error!?struct { offset: u64, granule: i64, next: u64, serial: i32 } {
        var buf: [282]u8 = undefined;
        const n = self.pr.source.readAt(self.pr.source.ctx, buf[0..27], offset) catch return Error.ReadError;
        if (n < 27 or !std.mem.startsWith(u8, buf[0..], "OggS")) return null;
        const nseg: usize = buf[26];
        const m = self.pr.source.readAt(self.pr.source.ctx, buf[27 .. 27 + nseg], offset + 27) catch return Error.ReadError;
        if (m < nseg) return null;
        var body_len: usize = 0;
        for (buf[27 .. 27 + nseg]) |seg| body_len += seg;
        const next: u64 = offset + 27 + nseg + body_len;
        if (next > self.pr.source.size) return null;
        // Verify the page CRC: a truncated or corrupt tail must not
        // report a duration the sequential reader cannot play. The
        // CRC is computed with the CRC field itself zeroed.
        const stored: u32 = readU32(&buf, 22);
        const granule: i64 = std.mem.readInt(i64, buf[6..14], .little);
        const serial: i32 = @bitCast(readU32(&buf, 14));
        var head_copy: [282]u8 = undefined;
        @memcpy(head_copy[0 .. 27 + nseg], buf[0 .. 27 + nseg]);
        @memset(head_copy[22..26], 0);
        var crc: u32 = oggCrc(0, head_copy[0 .. 27 + nseg]);
        var done: usize = 27 + nseg;
        while (done < next - offset) {
            const want: usize = @min(256, @as(usize, @intCast(next - offset)) - done);
            const got = self.pr.source.readAt(self.pr.source.ctx, buf[0..want], offset + done) catch return Error.ReadError;
            if (got < want) return null;
            crc = oggCrc(crc, buf[0..want]);
            done += want;
        }
        if (stored != crc) return null;
        return .{
            .offset = offset,
            .granule = granule,
            .next = next,
            .serial = serial,
        };
    }
};

fn mapOpusError(err: opus.Error) Error {
    return switch (err) {
        error.BadArg => Error.BadArg,
        error.InvalidState => Error.InvalidState,
        error.InvalidPacket => Error.InvalidPacket,
        error.BufferTooSmall => Error.InvalidPacket,
        error.AllocFail => Error.OutOfMemory,
        else => Error.InvalidPacket,
    };
}
