//! Ogg/Opus writer: takes Opus packets, gives back finished pages.
//!
//! The writer knows nothing about files or the encoder. It is built on
//! the vendored libogg framing layer (`ogg_c`); no libogg type appears
//! in any signature here. State is per-instance; there is no global
//! state.
//!
//! Paging rules (RFC 7845):
//! - `OpusHead` alone on the first page (BOS, granule 0, mapping
//!   family 0), `OpusTags` starts on the second page and ends it
//!   (granule 0); audio starts on a new page.
//! - Granule positions count 48 kHz decoded samples; only the
//!   final (EOS) granule adds the pre-skip offset.
//!   A page carries the position of the last packet that ends on it,
//!   or -1 if none does (libogg handles this from the packet granules
//!   given to `ogg_stream_packetin`).
//! - A page is emitted at least every `max_page_ms` of audio, counted
//!   by the writer itself (libogg's own pageout decides by bytes).
//! - The newest packet is always held back until the next one arrives
//!   or `finish` is called, so `flush` can never strand the
//!   end-of-stream page.
//! - DTX 1-byte packets are written like any other packet.
//!
//! Allocation happens in `init` (the pending-packet buffer, the
//! header/tag scratch, the comment copies) only — never per packet.
//! Every failure comes back as an error; nothing panics, and an
//! `ogg_stream_packetin` failure (which clears the whole stream in
//! libogg) is reported immediately instead of surfacing later as a
//! mysteriously empty flush.

const std = @import("std");
const opus = @import("opus");
const c = @import("ogg_c");

pub const Error = error{
    BadArg,
    InvalidState,
    InvalidPacket,
    OutOfMemory,
};

/// Errors returned by the writing methods: writer errors plus the
/// underlying `std.Io.Writer` failures.
pub const WriteError = Error || std.Io.Writer.Error;

pub const Options = struct {
    channels: u8,
    /// Informational only, stored in the `OpusHead` header.
    input_sample_rate: u32,
    /// Codec delay in 48 kHz samples, whatever the input rate
    /// (see `Encoder.preSkip48k`).
    pre_skip: u32,
    /// Stream serial number, chosen by the caller (tests use a fixed
    /// value for reproducible files).
    serial: u32,
    comments: []const []const u8 = &.{},
    /// Emit a page at least once per this many milliseconds of audio.
    max_page_ms: u32 = 1000,
    /// Header output gain, in Q8 (256 = unity).
    output_gain: i16 = 0,
};

pub const Writer = struct {
    alloc: std.mem.Allocator,
    stream: c.ogg_stream_state,
    channels: u8,
    input_sample_rate: u32,
    pre_skip: u32,
    serial: u32,
    max_page_ms: u32,
    output_gain: i16,

    comments: [][]const u8,
    tags_buf: []u8,

    /// Copy of the newest packet, not yet submitted to libogg.
    pending: []u8,
    pending_len: usize = 0,
    pending_samples: u32 = 0, // 48 kHz samples
    has_pending: bool = false,

    /// Samples (48 kHz) of packets already submitted to libogg.
    submitted_samples: u64 = 0,
    /// Submitted samples at the time of the last flush.
    last_page_samples: u64 = 0,

    headers_written: bool = false,
    finished: bool = false,

    pub fn init(alloc: std.mem.Allocator, options: Options) Error!Writer {
        if (options.channels != 1 and options.channels != 2) return Error.BadArg;
        if (std.mem.findScalar(u32, &opus.SampleRates, options.input_sample_rate) == null)
            return Error.BadArg;

        var self: Writer = .{
            .alloc = alloc,
            .stream = undefined,
            .channels = options.channels,
            .input_sample_rate = options.input_sample_rate,
            .pre_skip = options.pre_skip,
            .serial = options.serial,
            .max_page_ms = options.max_page_ms,
            .output_gain = options.output_gain,
            .comments = &.{},
            .tags_buf = &.{},
            .pending = &.{},
        };
        errdefer self.deinitPartial();

        // Keep the caller's comments for the header, owned by us.
        var comment_list = std.ArrayList([]const u8).empty;
        errdefer {
            for (comment_list.items) |comment| alloc.free(comment);
            comment_list.deinit(alloc);
        }
        for (options.comments) |comment| {
            const duped = try alloc.dupe(u8, comment);
            comment_list.append(alloc, duped) catch |err| {
                alloc.free(duped);
                return err;
            };
        }
        self.comments = try comment_list.toOwnedSlice(alloc);

        self.tags_buf = try alloc.alloc(u8, tagsSize(options.comments, opus.versionString()));
        buildTags(self.tags_buf, options.comments, opus.versionString());

        self.pending = try alloc.alloc(u8, opus.max_packet_bytes);

        if (c.ogg_stream_init(&self.stream, @intCast(options.serial)) != 0)
            return Error.OutOfMemory;
        return self;
    }

    fn deinitPartial(self: *Writer) void {
        for (self.comments) |comment| self.alloc.free(comment);
        if (self.comments.len > 0) self.alloc.free(self.comments);
        if (self.tags_buf.len > 0) self.alloc.free(self.tags_buf);
        if (self.pending.len > 0) self.alloc.free(self.pending);
    }

    pub fn deinit(self: *Writer) void {
        _ = c.ogg_stream_clear(&self.stream);
        self.deinitPartial();
    }

    /// Writes the two header pages: `OpusHead` alone (BOS, granule 0),
    /// then `OpusTags` (granule 0) ending its page.
    pub fn writeHeaders(self: *Writer, out: *std.Io.Writer) WriteError!void {
        if (self.headers_written or self.finished) return Error.InvalidState;

        var head: [19]u8 = .{
            'O', 'p', 'u', 's', 'H', 'e', 'a', 'd',
            1, // version
            self.channels,
            0, 0, // pre_skip u16 LE
            0, 0, 0, 0, // input_sample_rate u32 LE
            0, 0, // output_gain i16 LE
            0, // channel mapping family 0
        };
        std.mem.writeInt(u16, head[10..12], @intCast(self.pre_skip), .little);
        std.mem.writeInt(u32, head[12..16], self.input_sample_rate, .little);
        std.mem.writeInt(i16, head[16..18], self.output_gain, .little);

        try self.packetIn(&head, 0, 1, 0);
        try self.flushPages(out);

        try self.packetIn(self.tags_buf, 0, 0, 0);
        try self.flushPages(out);

        self.headers_written = true;
    }

    /// Queues an Opus packet. The packet itself is held back until the
    /// next packet arrives or `finish` is called; the previously held
    /// packet is submitted now. `packet` must be non-empty (a 1-byte
    /// DTX packet is fine).
    pub fn writePacket(self: *Writer, out: *std.Io.Writer, packet: []const u8) WriteError!void {
        if (self.finished or !self.headers_written) return Error.InvalidState;
        if (packet.len == 0) return Error.BadArg;
        if (packet.len > opus.max_packet_bytes) return Error.InvalidPacket;
        const samples = opus.packetSamples(packet, 48_000) catch |err| switch (err) {
            error.BadArg => return Error.BadArg,
            else => return Error.InvalidPacket,
        };

        if (self.has_pending) {
            // Granule counts decoded samples only, without the
            // pre-skip offset: the cumulative packet length, as
            // libopusenc does. Only the final EOS granule (finish)
            // adds pre_skip.
            const granule: i64 = @as(i64, @intCast(self.submitted_samples + self.pending_samples));
            try self.packetIn(self.pending[0..self.pending_len], granule, 0, 0);
            self.submitted_samples += self.pending_samples;
            self.has_pending = false;
            self.pending_len = 0;
            self.pending_samples = 0;
            try self.maybeFlushByTime(out);
        }

        @memcpy(self.pending[0..packet.len], packet);
        self.pending_len = packet.len;
        self.pending_samples = samples;
        self.has_pending = true;
    }

    /// Ends the current page now, without an end-of-stream mark and
    /// without submitting the held packet.
    pub fn flush(self: *Writer, out: *std.Io.Writer) WriteError!void {
        if (self.finished or !self.headers_written) return Error.InvalidState;
        try self.flushPages(out);
        self.last_page_samples = self.submitted_samples;
    }

    /// Writes the held packet as the last packet (EOS) with granule
    /// `pre_skip + total_samples`, where `total_samples` is the input
    /// length in 48 kHz samples, without pre-skip. The end (as a
    /// decoded-sample count) must lie inside the held packet: at or
    /// after the end of the submitted packets and strictly before
    /// the held packet's end. Otherwise `finish` errors and nothing
    /// further is written. For an empty recording, encode one
    /// silence frame and call `finish(out, 0)`.
    pub fn finish(self: *Writer, out: *std.Io.Writer, total_samples: u64) WriteError!void {
        if (self.finished or !self.headers_written) return Error.InvalidState;
        if (!self.has_pending) return Error.BadArg;
        const target: u64 = @as(u64, self.pre_skip) + total_samples;
        if (target < self.submitted_samples) return Error.BadArg;
        if (target >= self.submitted_samples + self.pending_samples) return Error.BadArg;

        const granule: i64 = @as(i64, self.pre_skip) + @as(i64, @intCast(total_samples));
        try self.packetIn(self.pending[0..self.pending_len], granule, 0, 1);
        self.has_pending = false;
        self.pending_len = 0;
        self.pending_samples = 0;
        try self.flushPages(out);
        self.finished = true;
    }

    fn maybeFlushByTime(self: *Writer, out: *std.Io.Writer) WriteError!void {
        const threshold: u64 = @as(u64, self.max_page_ms) * 48; // 48 kHz samples per ms
        if (self.submitted_samples - self.last_page_samples >= threshold) {
            try self.flushPages(out);
            self.last_page_samples = self.submitted_samples;
        }
    }

    fn packetIn(self: *Writer, data: []const u8, granule: i64, bos: c_long, eos: c_long) Error!void {
        var op: c.ogg_packet = .{
            .packet = @constCast(data.ptr),
            .bytes = @intCast(data.len),
            .b_o_s = bos,
            .e_o_s = eos,
            .granulepos = granule,
            .packetno = 0,
        };
        if (c.ogg_stream_packetin(&self.stream, &op) < 0) return Error.OutOfMemory;
    }

    fn flushPages(self: *Writer, out: *std.Io.Writer) WriteError!void {
        while (true) {
            var og: c.ogg_page = undefined;
            if (c.ogg_stream_flush(&self.stream, &og) == 0) break;
            try out.writeAll(og.header[0..@intCast(og.header_len)]);
            try out.writeAll(og.body[0..@intCast(og.body_len)]);
        }
    }
};

fn tagsSize(comments: []const []const u8, vendor: []const u8) usize {
    var size: usize = 8 + 4 + vendor.len + 4;
    for (comments) |comment| size += 4 + comment.len;
    return size;
}

fn putU32(buf: []u8, pos: *usize, value: u32) void {
    buf[pos.*] = @intCast(value & 0xFF);
    buf[pos.* + 1] = @intCast((value >> 8) & 0xFF);
    buf[pos.* + 2] = @intCast((value >> 16) & 0xFF);
    buf[pos.* + 3] = @intCast((value >> 24) & 0xFF);
    pos.* += 4;
}

fn buildTags(buf: []u8, comments: []const []const u8, vendor: []const u8) void {
    var pos: usize = 0;
    @memcpy(buf[pos .. pos + 8], "OpusTags");
    pos += 8;
    putU32(buf, &pos, @intCast(vendor.len));
    @memcpy(buf[pos .. pos + vendor.len], vendor);
    pos += vendor.len;
    putU32(buf, &pos, @intCast(comments.len));
    for (comments) |comment| {
        putU32(buf, &pos, @intCast(comment.len));
        @memcpy(buf[pos .. pos + comment.len], comment);
        pos += comment.len;
    }
    std.debug.assert(pos == buf.len);
}
