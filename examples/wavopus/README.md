# wavopus — a standalone zopus CLI

A small `wav <-> zop` converter that consumes **zopus as a path
dependency** — the same wiring any Zig project would use (see the main
[README](../../README.md#using-it)).

## Commands

```sh
zig build                 # builds zig-out/bin/wavopus
zig build test            # runs the unit tests (17, on the leak-checked test allocator)

zig-out/bin/wavopus encode <in.wav> <out.zop> [-b kbps]   # default -b 32
zig-out/bin/wavopus decode <in.zop> <out.wav> [-r rate] [-c channels]
```

`-r`/`-c` are optional on decode: the `.zop` header records the rate
and channels the file was encoded for, and the flags override it.

## What it shows

- **Reading 16-bit PCM WAV** — header parsing (including
  `WAVE_FORMAT_EXTENSIBLE` with a PCM sub-format) and validation:
  channels must be 1 or 2, the rate must be non-zero, only 16-bit PCM
  is accepted. Malformed inputs get clean errors, never a panic.
- **Resampling** — a clearly-labeled demo-grade linear resampler for
  non-48 kHz input (Opus encodes at 48 kHz internally).
- **The zopus API** — `opus.Encoder.init` / `setBitrate` /
  `getLookahead` / `encode` and `opus.Decoder.init` / `decode`, with
  real error handling.
- **Carrying packets, aligned** — a deliberately trivial `.zop`
  container: a 16-byte header (magic, pre-skip, rate, channels,
  reserved byte) plus `[u32 little-endian length][packet bytes]`.
  The header's pre-skip is the encoder's `OPUS_GET_LOOKAHEAD` delay,
  recorded in 48 kHz samples; decode scales it to the output rate
  (312 @48k → 156 @24k → 52 @8k) and drops that many samples from
  the head — without it the round trip starts one codec-delay late
  and ends one delay short, and without the scaling an 8 kHz decode
  drops 6x too much (a t=0 click vanishes). Not Ogg/Opus (hence the
  extension); a real product would write Ogg, which carries the same
  pre-skip.

## Tests

17 unit tests on `std.testing.allocator` (leak-checked): the
resampler (identity, half-rate), an encode/decode round trip, the WAV
parser (standard header, odd-sized chunk padding, zero channels, zero
rate, >2 channels, spec-conformant extensible PCM built byte-for-byte
by hand, extensible float rejected on the GUID), and the container
(header round trip, reserved byte, bad magic, 60 ms packets — legal
Opus frame sizes beyond 20 ms must decode, pre-skip overflow guard,
pre-skip scaling to the decode rate).

## Notes

- Only 16-bit PCM WAV input is supported (no float/8-bit/IMA).
- The resampler is for demos: linear interpolation, no anti-aliasing.
  For real work, feed 48 kHz WAVs.
- `zig build` in this directory does not touch the parent repo's
  `zig-out`; it builds everything it needs into
  `examples/wavopus/.zig-cache`. The root build's `zig build examples`
  step runs this directory's build and tests from the top level.