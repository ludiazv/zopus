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
//! The same `*_REQUEST` pattern is used for every other CTL below.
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

/// Maximum size of one Opus packet, in bytes. Derived from the Opus
/// packet format (RFC 7845 / opus spec): a packet carries at most 8192
/// bytes of payload, so a buffer of this size always holds the result
/// of `encode`/`encodeFloat`. libopus itself recommends 4000 bytes as
/// an everyday bound; 8192 is the safe "cannot overflow" bound.
pub const max_packet_bytes: usize = 8192;

/// Frame durations accepted by libopus, in milliseconds. The sample
/// count depends on the sample rate; use `frameSamples` to convert.
/// Durations above 60 ms are split internally by the encoder into
/// smaller sub-frames, which is why 80, 100 and 120 ms work even
/// though the classic documentation only lists up to 60 ms.
pub const FrameDuration = enum {
    ms2_5,
    ms5,
    ms10,
    ms20,
    ms40,
    ms60,
    ms80,
    ms100,
    ms120,

    /// Number of 2.5 ms units in this duration (1, 2, 4, 8, 16, 24, 32,
    /// 40, 48). One unit is `sample_rate / 400` samples per channel.
    pub fn units(self: FrameDuration) usize {
        return switch (self) {
            .ms2_5 => 1,
            .ms5 => 2,
            .ms10 => 4,
            .ms20 => 8,
            .ms40 => 16,
            .ms60 => 24,
            .ms80 => 32,
            .ms100 => 40,
            .ms120 => 48,
        };
    }

    /// Samples per channel for this duration at `sample_rate`
    /// (8/12/16/24/48 kHz), or null for an unsupported rate.
    pub fn frameSamples(self: FrameDuration, sample_rate: u32) ?usize {
        if (!isSupportedSampleRate(sample_rate)) return null;
        return self.units() * (sample_rate / 400);
    }
};

fn isSupportedSampleRate(rate: u32) bool {
    return std.mem.findScalar(u32, &SampleRates, rate) != null;
}

/// True if `frame_samples` (per channel) is a valid Opus frame at
/// `sample_rate`: a multiple of 2.5 ms whose duration is one of the
/// `FrameDuration` values.
fn isValidFrameSize(sample_rate: u32, frame_samples: usize) bool {
    if (!isSupportedSampleRate(sample_rate) or frame_samples == 0) return false;
    const unit = sample_rate / 400; // samples per 2.5 ms
    if (frame_samples % unit != 0) return false;
    const units = frame_samples / unit;
    return switch (units) {
        1, 2, 4, 8, 16, 24, 32, 40, 48 => true,
        else => false,
    };
}

/// True if `frame_samples` is a multiple of 2.5 ms at `sample_rate`.
/// Packet-loss concealment and FEC require exactly this (libopus
/// rejects anything else for PLC/FEC).
fn isMultipleOf2_5ms(sample_rate: u32, frame_samples: usize) bool {
    if (!isSupportedSampleRate(sample_rate) or frame_samples == 0) return false;
    return frame_samples % (sample_rate / 400) == 0;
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

/// Returns the libopus version string, e.g. `"LibOpus 1.6.1"`. The
/// returned slice points into static storage owned by libopus and
/// must not be freed.
pub fn versionString() []const u8 {
    return std.mem.span(c.opus_get_version_string());
}

/// Returns the number of samples per channel in `packet` at
/// `sample_rate`, without decoding it (`opus_packet_get_nb_samples`).
/// The sample rate must be one of the supported rates (a multiple of
/// 400, as libopus requires). Useful for placing packets in time in a
/// container such as Ogg.
pub fn packetSamples(packet: []const u8, sample_rate: u32) Error!u32 {
    if (packet.len == 0 or !isSupportedSampleRate(sample_rate))
        return Error.BadArg;
    const ret = c.opus_packet_get_nb_samples(packet.ptr, @intCast(packet.len), @intCast(sample_rate));
    if (ret < 0) return mapError(ret);
    return @intCast(ret);
}

pub const Encoder = struct {
    handle: *c.OpusEncoder,
    sample_rate: u32,
    channels: u8,

    /// Creates an encoder for `sample_rate` (8/12/16/24/48 kHz), `channels`
    /// (1 or 2), and the given application. Returns an error on invalid
    /// input or allocation failure; the caller must call `deinit` on the
    /// returned encoder.
    ///
    /// Threading: an `Encoder` is per-stream state and is not safe for
    /// concurrent use from several threads on the same instance, but
    /// different encoders may run on different threads. `encode`,
    /// `encodeFloat` and all setters do not allocate and do not lock,
    /// so they may run on a real-time audio thread once the encoder has
    /// been created. The build defines `VAR_ARRAYS`, so libopus's
    /// scratch memory is stack-allocated: budget stack for the frame
    /// size and channel count before using an encoder on a thread with
    /// a small stack.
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
        return .{ .handle = handle, .sample_rate = sample_rate, .channels = channels };
    }

    pub fn deinit(self: *Encoder) void {
        c.opus_encoder_destroy(self.handle);
        self.handle = undefined;
    }

    /// Samples per channel for `duration` at this encoder's sample
    /// rate. Always succeeds: the rate was validated at `init`.
    pub fn frameSamples(self: *const Encoder, duration: FrameDuration) usize {
        return duration.units() * (self.sample_rate / 400);
    }

    /// Sets the bitrate in bits per second (OPUS_SET_BITRATE_REQUEST).
    /// May be called between frames; takes effect on the next frame.
    pub fn setBitrate(self: *Encoder, bits_per_second: i32) Error!void {
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_SET_BITRATE_REQUEST, bits_per_second);
        if (ret < 0) return mapError(ret);
    }

    /// Sets the encoder complexity, 0 (fastest) .. 10 (highest
    /// quality). May be called between frames.
    pub fn setComplexity(self: *Encoder, complexity: u8) Error!void {
        if (complexity > 10) return Error.BadArg;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_SET_COMPLEXITY_REQUEST, @as(c_int, complexity));
        if (ret < 0) return mapError(ret);
    }

    /// Returns the current complexity (0..10).
    pub fn getComplexity(self: *Encoder) Error!i32 {
        var value: c_int = 0;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_GET_COMPLEXITY_REQUEST, &value);
        if (ret < 0) return mapError(ret);
        return value;
    }

    /// Enables or disables DTX (discontinuous transmission). With DTX
    /// on, silence produces 1-2 byte packets instead of full-size
    /// packets. May be called between frames.
    pub fn setDtx(self: *Encoder, enabled: bool) Error!void {
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_SET_DTX_REQUEST, @as(c_int, @intFromBool(enabled)));
        if (ret < 0) return mapError(ret);
    }

    /// Returns whether DTX is enabled.
    pub fn getDtx(self: *Encoder) Error!bool {
        var value: c_int = 0;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_GET_DTX_REQUEST, &value);
        if (ret < 0) return mapError(ret);
        return value != 0;
    }

    /// Enables or disables VBR (variable bit rate). VBR is the libopus
    /// default; this makes the choice explicit. May be called between
    /// frames.
    pub fn setVbr(self: *Encoder, enabled: bool) Error!void {
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_SET_VBR_REQUEST, @as(c_int, @intFromBool(enabled)));
        if (ret < 0) return mapError(ret);
    }

    /// Returns whether VBR is enabled.
    pub fn getVbr(self: *Encoder) Error!bool {
        var value: c_int = 0;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_GET_VBR_REQUEST, &value);
        if (ret < 0) return mapError(ret);
        return value != 0;
    }

    /// Enables or disables constrained VBR (VBR with a peak-rate
    /// limit). Only meaningful with VBR on. May be called between
    /// frames.
    pub fn setVbrConstraint(self: *Encoder, enabled: bool) Error!void {
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_SET_VBR_CONSTRAINT_REQUEST, @as(c_int, @intFromBool(enabled)));
        if (ret < 0) return mapError(ret);
    }

    /// Returns whether constrained VBR is enabled.
    pub fn getVbrConstraint(self: *Encoder) Error!bool {
        var value: c_int = 0;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_GET_VBR_CONSTRAINT_REQUEST, &value);
        if (ret < 0) return mapError(ret);
        return value != 0;
    }

    /// Resets the encoder state (OPUS_RESET_STATE), ready for a new
    /// stream without creating a new encoder. libopus keeps the user
    /// settings (bitrate, complexity, DTX and the others above) across
    /// the reset: complexity and DTX are read back and verified by
    /// test. There is no bitrate getter in the wrapper, so bitrate
    /// preservation follows libopus rather than a wrapper-level test.
    /// Audio already buffered is dropped, so the next frame starts a
    /// fresh stream.
    pub fn reset(self: *Encoder) Error!void {
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_RESET_STATE);
        if (ret < 0) return mapError(ret);
    }

    /// Returns the total samples of delay added by the codec
    /// (OPUS_GET_LOOKAHEAD_REQUEST). Per the libopus 1.6.1 header this CTL
    /// is valid on the encoder, not the decoder: it returns the encoder's
    /// contribution plus the fixed decoder contribution (Fs/400 plus
    /// delay_compensation). The decoded output begins this many samples
    /// late relative to the input. The value is in samples at this
    /// encoder's sample rate; use `preSkip48k` for the 48 kHz value
    /// an Ogg header needs.
    pub fn getLookahead(self: *Encoder) Error!c_int {
        var lookahead: c_int = 0;
        const ret = c.opus_encoder_ctl(self.handle, c.OPUS_GET_LOOKAHEAD_REQUEST, &lookahead);
        if (ret < 0) return mapError(ret);
        return lookahead;
    }

    /// The codec delay (pre-skip) in 48 kHz samples, whatever this
    /// encoder's sample rate. This is the value an Ogg `OpusHead`
    /// stores; libopus only reports the delay at the encoder's rate,
    /// so converting here prevents the classic factor-of-3 mistake.
    pub fn preSkip48k(self: *Encoder) Error!u32 {
        const lookahead = try self.getLookahead();
        if (lookahead < 0) return Error.InternalError;
        return @intCast(@as(i64, lookahead) * @as(i64, @intCast(48_000 / self.sample_rate)));
    }

    /// How many silence samples (per channel, at this encoder's rate)
    /// must be encoded after `input_samples` so that every input
    /// sample is pushed out of the encoder: the number of frames is
    /// `ceil((input_samples + lookahead) / frame_samples)` and the
    /// remainder beyond the input is silence. `frame_samples` must be
    /// a valid frame size at this encoder's rate. Encoding exactly
    /// that much silence and no more keeps the stream length exact;
    /// encoding less leaves input samples unemitted.
    pub fn trailingSilence(self: *Encoder, frame_samples: usize, input_samples: usize) Error!usize {
        if (!isValidFrameSize(self.sample_rate, frame_samples)) return Error.BadArg;
        const lookahead = try self.getLookahead();
        if (lookahead < 0) return Error.InternalError;
        const total_frames = (@as(usize, @intCast(lookahead)) + input_samples + frame_samples - 1) / frame_samples;
        return total_frames * frame_samples - input_samples;
    }

    /// Encodes one frame of interleaved `i16` PCM. `pcm.len` must be
    /// `channels * frame_samples` where frame_samples is a valid size
    /// at this encoder's rate (2.5/5/10/20/40/60/80/100/120 ms, i.e.
    /// `rate * ms / 1000`). Returns the written prefix of `out`;
    /// `out` must be large enough or BufferTooSmall is returned.
    /// Does not allocate or lock; see the type comment.
    pub fn encode(self: *Encoder, pcm: []const i16, out: []u8) Error![]u8 {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const frame_samples = pcm.len / self.channels;
        if (!isValidFrameSize(self.sample_rate, frame_samples)) return Error.BadArg;
        if (out.len == 0) return Error.BadArg;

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

    /// Encodes one frame of interleaved `f32` PCM (`opus_encode_float`).
    /// Same frame-size, length and output rules as `encode`. Does not
    /// allocate or lock; see the type comment.
    pub fn encodeFloat(self: *Encoder, pcm: []const f32, out: []u8) Error![]u8 {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const frame_samples = pcm.len / self.channels;
        if (!isValidFrameSize(self.sample_rate, frame_samples)) return Error.BadArg;
        if (out.len == 0) return Error.BadArg;

        const ret = c.opus_encode_float(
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
    sample_rate: u32,
    channels: u8,

    /// Maximum samples per channel of any one packet (120 ms at
    /// 48 kHz). A decode buffer of `max_frame_samples * channels`
    /// elements fits every packet at every sample rate.
    pub const max_frame_samples: usize = 5760;

    /// Creates a decoder for `sample_rate` (8/12/16/24/48 kHz) and
    /// `channels` (1 or 2). Returns an error on invalid input or
    /// allocation failure; the caller must call `deinit` on the returned
    /// decoder.
    pub fn init(sample_rate: u32, channels: u8) Error!Decoder {
        if (!isSupportedSampleRate(sample_rate) or (channels != 1 and channels != 2))
            return Error.BadArg;

        var err_code: c_int = c.OPUS_INTERNAL_ERROR;
        const handle = c.opus_decoder_create(@intCast(sample_rate), @intCast(channels), &err_code) orelse return mapError(err_code);
        return .{ .handle = handle, .sample_rate = sample_rate, .channels = channels };
    }

    pub fn deinit(self: *Decoder) void {
        c.opus_decoder_destroy(self.handle);
        self.handle = undefined;
    }

    /// Resets the decoder state (OPUS_RESET_STATE), discarding all
    /// history. Needed after a jump in a file: the next packet is
    /// decoded as if it started a fresh stream.
    pub fn reset(self: *Decoder) Error!void {
        const ret = c.opus_decoder_ctl(self.handle, c.OPUS_RESET_STATE);
        if (ret < 0) return mapError(ret);
    }

    /// Sets the output gain, in Q8 (OPUS_SET_GAIN_REQUEST): 256 is
    /// unity gain. Used to apply the `output_gain` field of an Ogg
    /// `OpusHead` header.
    pub fn setGain(self: *Decoder, q8: i16) Error!void {
        const ret = c.opus_decoder_ctl(self.handle, c.OPUS_SET_GAIN_REQUEST, @as(c_int, q8));
        if (ret < 0) return mapError(ret);
    }

    /// Returns the current output gain, in Q8.
    pub fn getGain(self: *Decoder) Error!i16 {
        var value: c_int = 0;
        const ret = c.opus_decoder_ctl(self.handle, c.OPUS_GET_GAIN_REQUEST, &value);
        if (ret < 0) return mapError(ret);
        return @intCast(value);
    }

    /// Decodes one packet into `pcm` (interleaved `i16`). Returns the
    /// number of samples per channel written. An empty packet is an
    /// error (`BadArg`), not packet loss: use `conceal` to signal a
    /// lost packet explicitly. `pcm` must hold at least
    /// `channels * frame_samples` for the frame size in the packet;
    /// otherwise BufferTooSmall.
    pub fn decode(self: *Decoder, packet: []const u8, pcm: []i16) Error!usize {
        if (packet.len == 0) return Error.BadArg;
        return self.decodeImpl(packet, pcm, 0);
    }

    /// Decodes one packet into `pcm` (interleaved `f32`,
    /// `opus_decode_float`). Same rules as `decode`, including the
    /// empty-packet rejection.
    pub fn decodeFloat(self: *Decoder, packet: []const u8, pcm: []f32) Error!usize {
        if (packet.len == 0) return Error.BadArg;
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const max_frame = pcm.len / self.channels;

        const ret = c.opus_decode_float(
            self.handle,
            packet.ptr,
            @intCast(packet.len),
            pcm.ptr,
            @intCast(max_frame),
            0, // decode_fec: plain decode
        );
        if (ret < 0) return mapError(ret);
        return @intCast(ret);
    }

    /// Packet-loss concealment into `pcm` (interleaved `i16`): writes
    /// a plausible frame for a packet that never arrived. The frame
    /// size (`pcm.len / channels`) must be a multiple of 2.5 ms at
    /// this decoder's rate, as libopus requires for PLC.
    pub fn conceal(self: *Decoder, pcm: []i16) Error!usize {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const frame_samples = pcm.len / self.channels;
        if (!isMultipleOf2_5ms(self.sample_rate, frame_samples)) return Error.BadArg;

        const ret = c.opus_decode(
            self.handle,
            null,
            0,
            pcm.ptr,
            @intCast(frame_samples),
            0,
        );
        if (ret < 0) return mapError(ret);
        return @intCast(ret);
    }

    /// Packet-loss concealment into `pcm` (interleaved `f32`).
    /// Same 2.5 ms multiple rule as `conceal`.
    pub fn concealFloat(self: *Decoder, pcm: []f32) Error!usize {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const frame_samples = pcm.len / self.channels;
        if (!isMultipleOf2_5ms(self.sample_rate, frame_samples)) return Error.BadArg;

        const ret = c.opus_decode_float(
            self.handle,
            null,
            0,
            pcm.ptr,
            @intCast(frame_samples),
            0,
        );
        if (ret < 0) return mapError(ret);
        return @intCast(ret);
    }

    fn decodeImpl(self: *Decoder, packet: []const u8, pcm: []i16, decode_fec: c_int) Error!usize {
        if (self.channels == 0) return Error.InvalidState;
        if (pcm.len % self.channels != 0) return Error.BadArg;
        const max_frame = pcm.len / self.channels;

        const ret = c.opus_decode(
            self.handle,
            packet.ptr,
            @intCast(packet.len),
            pcm.ptr,
            @intCast(max_frame),
            decode_fec,
        );
        if (ret < 0) return mapError(ret);
        return @intCast(ret);
    }
};

/// Returns true if the DRED extension is compiled OUT of this build.
///
/// libopus 1.6.1 always defines the public `opus_dred_*` API, but the
/// bodies are no-op stubs unless the upstream `ENABLE_DRED` definition is
/// set. With DRED disabled, `opus_dred_alloc` returns NULL and
/// `opus_dred_get_size()` returns 0.
pub fn dredDisabled() bool {
    var err: c_int = 0;
    const p = c.opus_dred_alloc(&err);
    return p == null and c.opus_dred_get_size() == 0;
}
