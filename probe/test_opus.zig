//! C2 probe test: references the required opus.h symbols with their expected
//! types (spec 1A). Compile-only: the tests are built, not run.
//!
//! Expected types follow the C header (opus.h / opus_defines.h /
//! opus_types.h) as translated for a Linux target. opus_int32 / opus_int16
//! are the translated typedefs from opus_types.h.
const std = @import("std");
const opus_c = @import("opus_c");

test "OPUS_OK" {
    const v: c_int = opus_c.OPUS_OK;
    comptime {
        std.debug.assert(v == 0);
    }
}

test "OPUS_APPLICATION_AUDIO" {
    const v: c_int = opus_c.OPUS_APPLICATION_AUDIO;
    comptime {
        std.debug.assert(v == 2049);
    }
}

test "OPUS_SET_BITRATE_REQUEST" {
    const v: c_int = opus_c.OPUS_SET_BITRATE_REQUEST;
    comptime {
        std.debug.assert(v == 4002);
    }
}

test "opus_encoder_create" {
    // OpusEncoder *opus_encoder_create(opus_int32 Fs, opus_int32 channels,
    //                                  opus_int32 application, int *error_code);
    const f: *const fn (opus_c.opus_int32, c_int, c_int, [*c]c_int) callconv(.c) ?*opus_c.OpusEncoder =
        opus_c.opus_encoder_create;
    _ = f;
}

test "opus_encode" {
    // opus_int32 opus_encode(OpusEncoder *st, const opus_int16 *pcm,
    //                        opus_int32 frame_size, opus_uint8 *data,
    //                        opus_int32 max_data_bytes);
    const f: *const fn (?*opus_c.OpusEncoder, [*c]const opus_c.opus_int16, c_int, [*c]u8, opus_c.opus_int32) callconv(.c) opus_c.opus_int32 =
        opus_c.opus_encode;
    _ = f;
}

test "pointer types" {
    const e: ?*opus_c.OpusEncoder = null;
    const d: ?*opus_c.OpusDecoder = null;
    _ = e;
    _ = d;
    comptime {
        // Both must be opaque structs (the library owns the layout).
        switch (@typeInfo(opus_c.OpusEncoder)) {
            .@"opaque" => {},
            else => @compileError("OpusEncoder must translate to an opaque struct"),
        }
        switch (@typeInfo(opus_c.OpusDecoder)) {
            .@"opaque" => {},
            else => @compileError("OpusDecoder must translate to an opaque struct"),
        }
    }
}