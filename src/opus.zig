//! zopus wrapper around the vendored libopus 1.6.1 (encode/decode only).
//!
//! The raw C API is exposed through the generated `opus_c` module
//! (translate-c output; no compiler-time C import anywhere). This wrapper validates
//! inputs in Zig before calling C, maps libopus error codes to a Zig error
//! set, and exposes no global state. It never panics on bad input.
//!
//! Bitrate is set with the `OPUS_SET_BITRATE_REQUEST` constant and
//! `opus_encoder_ctl`, not the `OPUS_SET_BITRATE(x)` function-like macro
//! (the translated macro is semantically incomplete; see probe/RESULTS.md).
//!
//! W1 (owner decision, 2026-10-16): the 1.6.1 archive exports the 24-bit
//! API (opus_encode24, opus_decode24, opus_decoder_dred_decode24) but this
//! wrapper deliberately does not expose it. Consumers that need 24-bit PCM
//! can call those symbols through the generated opus_c module or the C API.

const std = @import("std");
const c = @import("opus_c");

pub const Application = enum {
    voip,
    audio,
    restricted_lowdelay,
    /// 1.6.1 (W2, owner decision): OPUS_APPLICATION_RESTRICTED_SILK (2052).
    restricted_silk,
    /// 1.6.1 (W2, owner decision): OPUS_APPLICATION_RESTRICTED_CELT (2053).
    restricted_celt,

    pub fn cValue(app: Application) c_int {
        return switch (app) {
            .voip => c.OPUS_APPLICATION_VOIP,
            .audio => c.OPUS_APPLICATION_AUDIO,
            .restricted_lowdelay => c.OPUS_APPLICATION_RESTRICTED_LOWDELAY,
            .restricted_silk => c.OPUS_APPLICATION_RESTRICTED_SILK,
            .restricted_celt => c.OPUS_APPLICATION_RESTRICTED_CELT,
        };
    }
};

pub const Error = error{
    BadArg,
    BufferTooSmall,
    InternalError,
    InvalidPacket,
    Unimplemented,
    InvalidState,
    AllocFail,
};

/// Sample rates accepted by the Opus codec. 96 kHz is deliberately not
/// in this list: the 1.6.1 tree accepts it only when ENABLE_QEXT is
/// defined (src/opus_encoder.c, src/opus_decoder.c), and this build
/// leaves ENABLE_QEXT undefined (M3.1). A future QEXT enablement must
/// change this list explicitly - T10 asserts 96000 -> BadArg while QEXT
/// is off, so the break would be loud.
pub const SampleRates = [_]u32{ 8000, 12000, 16000, 24000, 48000 };

/// Per-channel frame sizes (in samples at the 48 kHz internal rate) that
/// Opus accepts: 2.5, 5, 10, 20, 40, and 60 ms.
pub const FrameSizes = [_]usize{ 120, 240, 480, 960, 1920, 2880 };

fn isSupportedSampleRate(rate: u32) bool {
    return std.mem.findScalar(u32, &SampleRates, rate) != null;
}

fn isValidFrameSize(frame_samples: usize) bool {
    return std.mem.findScalar(usize, &FrameSizes, frame_samples) != null;
}

/// Maps a negative libopus return code to the wrapper error set.
fn mapError(code: c_int) Error {
    return switch (code) {
        c.OPUS_BAD_ARG => Error.BadArg,
        c.OPUS_BUFFER_TOO_SMALL => Error.BufferTooSmall,
        c.OPUS_INTERNAL_ERROR => Error.InternalError,
        c.OPUS_INVALID_PACKET => Error.InvalidPacket,
        c.OPUS_UNIMPLEMENTED => Error.Unimplemented,
        c.OPUS_INVALID_STATE => Error.InvalidState,
        c.OPUS_ALLOC_FAIL => Error.AllocFail,
        else => Error.InternalError,
    };
}

pub const Encoder = struct {
    handle: *c.OpusEncoder,
    channels: u8,

    /// Creates an encoder for `sample_rate` (8/12/16/24/48 kHz), `channels`
    /// (1 or 2), and the given application. Returns an error on invalid
    /// input or allocation failure; the caller must call `deinit` on the
    /// returned encoder.
    pub fn init(sample_rate: u32, channels: u8, app: Application) Error!Encoder {
        if (!isSupportedSampleRate(sample_rate) or (channels != 1 and channels != 2))
            return Error.BadArg;

        var err_code: c_int = c.OPUS_INTERNAL_ERROR;
        const handle = c.opus_encoder_create(
            @intCast(sample_rate),
            @intCast(channels),
            app.cValue(),
            &err_code,
        ) orelse return mapError(err_code);
        return .{ .handle = handle, .channels = channels };
    }

    pub fn deinit(self: *Encoder) void {
        c.opus_encoder_destroy(self.handle);
        self.handle = undefined;
    }

    /// Sets the bitrate in bits per second (OPUS_SET_BITRATE_REQUEST).
    pub fn setBitrate(self: *Encoder, bits_per_second: i32) Error!void {
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_SET_BITRATE_REQUEST, bits_per_second);
        if (ret < 0) return mapError(ret);
    }

    /// Returns the total samples of delay added by the codec
    /// (OPUS_GET_LOOKAHEAD_REQUEST). Per the libopus 1.5.2 header this CTL
    /// is valid on the encoder, not the decoder: it returns the encoder's
    /// contribution plus the fixed decoder contribution (Fs/400 plus
    /// delay_compensation). The decoded output begins this many samples
    /// late relative to the input.
    pub fn getLookahead(self: *Encoder) Error!c_int {
        var lookahead: c_int = 0;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_GET_LOOKAHEAD_REQUEST, &lookahead);
        if (ret < 0) return mapError(ret);
        return lookahead;
    }

    /// Encodes one frame. `pcm.len` must equal `channels * frame_samples`
    /// where frame_samples is one of 120, 240, 480, 960, 1920, 2880
    /// (2.5/5/10/20/40/60 ms at 48 kHz). Returns the written prefix of
    /// `out`; `out` must be large enough or BufferTooSmall is returned.
    pub fn encode(self: *Encoder, pcm: []const i16, out: []u8) Error![]u8 {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const frame_samples = pcm.len / self.channels;
        if (!isValidFrameSize(frame_samples)) return Error.BadArg;

        const ret = c.opus_encode(
            self.handle,
            pcm.ptr,
            @intCast(frame_samples),
            out.ptr,
            @intCast(out.len),
        );
        if (ret < 0) return mapError(ret);
        return out[0..@intCast(ret)];
    }
};

pub const Decoder = struct {
    handle: *c.OpusDecoder,
    channels: u8,

    /// Creates a decoder for `sample_rate` (8/12/16/24/48 kHz) and
    /// `channels` (1 or 2). Returns an error on invalid input or
    /// allocation failure; the caller must call `deinit` on the returned
    /// decoder.
    pub fn init(sample_rate: u32, channels: u8) Error!Decoder {
        if (!isSupportedSampleRate(sample_rate) or (channels != 1 and channels != 2))
            return Error.BadArg;

        var err_code: c_int = c.OPUS_INTERNAL_ERROR;
        const handle = c.opus_decoder_create(@intCast(sample_rate), @intCast(channels), &err_code) orelse return mapError(err_code);
        return .{ .handle = handle, .channels = channels };
    }

    pub fn deinit(self: *Decoder) void {
        c.opus_decoder_destroy(self.handle);
        self.handle = undefined;
    }

    /// Decodes one packet into `pcm` (interleaved). Returns the number of
    /// samples per channel written. An empty packet triggers packet loss
    /// concealment. `pcm` must hold at least `channels * frame_samples`
    /// for the frame size in the packet; otherwise BufferTooSmall.
    pub fn decode(self: *Decoder, packet: []const u8, pcm: []i16) Error!usize {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const max_frame = pcm.len / self.channels;

        const data: [*c]const u8 = if (packet.len == 0) null else packet.ptr;
        const ret = c.opus_decode(
            self.handle,
            data,
            @intCast(packet.len),
            pcm.ptr,
            @intCast(max_frame),
            0, // decode_fec: plain decode
        );
        if (ret < 0) return mapError(ret);
        return @intCast(ret);
    }
};

/// Returns true if the DRED extension is compiled OUT of this build.
///
/// libopus 1.5.2 always defines the public `opus_dred_*` API, but the
/// bodies are no-op stubs unless the upstream `ENABLE_DRED` definition is
/// set. With DRED disabled, `opus_dred_alloc` returns NULL and
/// `opus_dred_get_size()` returns 0.
pub fn dredDisabled() bool {
    var err: c_int = 0;
    const p = c.opus_dred_alloc(&err);
    return p == null and c.opus_dred_get_size() == 0;
}