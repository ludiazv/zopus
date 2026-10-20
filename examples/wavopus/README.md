# wavopus — a standalone zopus CLI

A small `wav <-> opus` converter that consumes **zopus as a path
dependency** — the same wiring any Zig project would use (see the main
[README](../../README.md#using-it)).

## Commands

```sh
zig build                 # builds zig-out/bin/wavopus
zig build test            # runs the unit tests (WAV read/write, resampler)

zig-out/bin/wavopus encode <in.wav> <out.opus> [-b kbps]   # default -b 32
zig-out/bin/wavopus decode <in.opus> <out.wav> [-r rate] [-c channels]
```

## What it shows

- **Reading 16-bit PCM WAV** — header parsing and the `i16` samples.
- **Resampling** — a clearly-labeled demo-grade linear resampler for
  non-48 kHz input (Opus encodes at 48 kHz internally).
- **The zopus API** — `opus.Encoder.init` / `setBitrate` / `encode` and
  `opus.Decoder.init` / `decode`, with real error handling.
- **Carrying packets** — a deliberately trivial container: each Opus
  packet is stored as `[u32 little-endian length][packet bytes]`.
  Opus packets carry no timestamps or channel info, so the decode side
  takes the output rate/channels as flags.

## Notes

- Only 16-bit PCM WAV input is supported (no float/8-bit/IMA).
- The resampler is for demos: linear interpolation, no anti-aliasing.
  For real work, feed 48 kHz WAVs.
- `zig build` in this directory does not touch the parent repo's
  `zig-out`; it builds everything it needs into `examples/wavopus/.zig-cache`.