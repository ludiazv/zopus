# Plan: zopus changes for zigpipe (`zopus-feedback.md`)

**Date:** 2026-12-25
**Status:** Stage 1 (codec) committed (`4b38f35`). Stage 2 (Ogg)
implemented and tested (see §4.6). No tag will be made by the implementer; the owner
tags `0.17.1-1.6.1` at the end, once both stages are done.
**Source:** `zopus-feedback.md`, checked against zopus commit `2468d03`
(libopus 1.6.1) with Zig 0.17.1. Names/signatures were suggestions; all
decisions below were confirmed by the owner.

## 1. How zigpipe uses zopus

- Audio is interleaved `f32`, in 10 ms blocks, mono or stereo.
- Encoding runs on an audio thread: it may not allocate, lock, or touch files.
- Finished packets go through a queue to an I/O thread, which builds Ogg
  pages and writes the file. **Encoder, Ogg writer and file must be separate.**
- Reading/decoding runs on a file thread; it may allocate and block.
- Defaults: mono, `voip`, 24 kbit/s VBR, complexity 10, 20 ms frames, DTX on.
  Input at 16, 24 or 48 kHz.

## 2. Decisions (all settled)

| # | Decision |
|---|---|
| 1 | Licence for the project's own code: **BSD-3**, `Copyright (c) 2026, ldiaz`. (libopus and libogg use BSD-3 too.) |
| 2 | **No tag during the work.** The owner makes one tag, `0.17.1-1.6.1`, at the end. Implementation happens in two stages: (1) codec with all cheap `should`s, (2) Ogg. |
| 3 | **Ogg via libogg 1.3.6**, vendored under `third_party/ogg`, pinned at commit `be05b13e98b048f0b5a0f5fa8ce514d56db5f822`. Only `framing.c`, `crctable.h` and the headers (`bitwise.c` is for other codecs and `framing.c` does not use it). `config_types.h` does not exist in the source tree; generate it in `build.zig` (copy zigpipe's `addOgg`). Leave `HAVE_CONFIG_H` **undefined** (with it defined, `framing.c` looks for a `config.h`). No libogg types in the public API. |
| 4 | **One public `ogg` module** (`ogg.Writer`, `ogg.Reader`, `ogg.PacketReader`). `src/ogg_writer.zig` and `src/ogg_reader.zig` are internal implementation files behind `src/ogg.zig`, movable later. |
| 5 | **Reader source: an interface**, not a struct around `Io.File`:<br>`pub const Source = struct { ctx: *anyopaque, size: u64, readAt: *const fn (ctx: *anyopaque, buf: []u8, offset: u64) anyerror!usize }` (0 = end). A read error is always an error, never EOF. Ready-made sources: a caller-kept `FileSource` struct (`var fs = try ogg.FileSource.init(io, file)`, size read once; `fs.source()` gives the `Source`; a pipe is a clear error) and a slice-backed source. The caller opens and closes the file; the size is fixed at init. Buffering (64 kB) lives inside the reader. Tests add purpose-built failing sources. |
| 6 | **`finish(out, total_samples)` takes 48 kHz samples**: the input length without pre-skip; the last page gets granule `pre_skip + total_samples`. Frames to encode: `ceil((input + lookahead) / frame)` at the encoder's rate, the rest silence; pure helper `enc.trailingSilence(frame_samples, input_samples)`. The end must lie inside the last packet — otherwise `finish` returns an error instead of writing a wrong length. The newest packet is always held back until the next one arrives or `finish` is called (so `flush` cannot strand the end-of-stream page). An empty recording needs no special case: encode one silence frame, call `finish(out, 0)`. |
| 7 | **Empty packet → `BadArg`** (no silent PLC in `decode`). `conceal` is explicit, in `i16` and `f32`, accepting only multiples of 2.5 ms. 1-byte DTX packets are normal packets, not losses. A 0-byte packet inside an Ogg file is treated as lost and decoding carries on. |
| 8 | **Root exports now:** `Encoder`, `Decoder`, `ogg` (when it exists) and the helpers at the top of `src/root.zig`; keep the nested `.opus` for existing code. |
| 9 | **Scope:** Stage 1 includes all cheap codec `should`s. For Ogg, the packet layer and gap information belong to the core; ignoring other streams and accepting a non-zero first granule are cheap and included. Chained files: **stop at the end of the first stream**, documented; playing them all comes later. Trap: `duration()` searches from the end of the file and must check the stream's **serial** number, or it returns the last stream's position. |

## 3. Stage 1 — codec (implemented, under review)

### 3.1 What was done

Files: `src/opus.zig` (rewritten), `src/root.zig`, `tests/test.zig`,
`README.md`, `build.zig.zon`, new `LICENSE`.

- `Encoder`/`Decoder` now store `sample_rate` alongside `channels`.
- Frame validation is per-rate. `FrameDuration` (`ms2_5` … `ms120`) with
  `frameSamples(rate) = (rate/400) × units`, units 1,2,4,8,16,24,32,40,48.
  The old 48 kHz-only `FrameSizes` table is gone. Verified against the
  vendored `frame_size_select`/`opus_encode_native`: 80/100/120 ms work
  (the encoder splits them internally).
- `encodeFloat`, `decodeFloat`, and top-level `packetSamples(packet, rate)`
  (empty packet or unsupported rate → `BadArg`; the rate must be a
  multiple of 400, which all supported rates are).
- CTLs via `*_REQUEST` constants (the translated function-like macros
  are incomplete): `setComplexity` (0–10, validated in Zig),
  `setDtx`, `setVbr`, `setVbrConstraint`, each with a getter; all safe
  between frames and allocation/lock-free (documented on `Encoder`).
- `reset()` on encoder and decoder. Doc comment records that bitrate,
  complexity and DTX survive (test-pinned).
- `max_packet_bytes = 8192` (Opus packet-format maximum; libopus merely
  recommends 4000), `Decoder.max_frame_samples = 5760`, `preSkip48k()`
  (`lookahead × 48000 / rate`, always exact), `trailingSilence()`
  (`ceil((input + lookahead) / frame) × frame − input`; invalid frame
  size → `BadArg`), `versionString()`, `setGain`/`getGain` (Q8).
- `decode`/`decodeFloat` reject empty packets with `BadArg`.
  `conceal`/`concealFloat` write PLC frames for multiples of 2.5 ms
  only. (A shared private `decodeImpl` backs the `i16` decode.)
- `src/root.zig` re-exports the top-level names; `pub const opus` kept.
- `LICENSE`: BSD-3, `Copyright (c) 2026, ldiaz`; added to
  `build.zig.zon` `.paths`.
- README: frame-size list corrected (2.5–120 ms, rate-scaled), test
  count 17 → 24.

### 3.2 Tests added (24 total)

- 20 ms round trip at all five rates, mono/stereo, `i16` and `f32`;
  `packetSamples` agrees with the frame size.
- All nine durations at all rates: encode, `packetSamples` (native and
  48 kHz views), decode returns the full frame.
- Setters changed between frames; getters read back; `setComplexity(11)`
  → `BadArg`.
- DTX at 16 kHz / `voip` / 24 kbit/s: 60 silence frames collapse to
  ≤ 2-byte packets; a captured tiny packet is a valid 20 ms packet and
  decodes.
- `reset()` keeps bitrate/complexity/DTX; decoder `reset()` + `conceal`
  + `setGain`/`getGain`.
- `preSkip48k` scaling (16 kHz × 3), `trailingSilence` frame alignment.
- T4 empty packet now asserts `BadArg` plus explicit `conceal`;
  `conceal` rejects non-multiples of 2.5 ms.

### 3.3 Verification (2026-12-25)

- `zig build test` — pass (24 tests; T9 golden hashes unchanged).
- `zig build` — pass (external C consumer ok).
- `zig build examples` — pass (`wavopus` unchanged, still green).
- `zig build cross-check` — pass (baseline/v2/v3/v4/reference; T1/T3/T3-ext/T7/T8).

### 3.4 Reviewer checklist for Stage 1

- Frame validation table vs. the vendored encoder; the `rate/400`
  arithmetic for all five rates.
- CTL argument widths (variadic calls must pass C-compatible integers;
  booleans are widened to `c_int`).
- `reset()` claim in the doc comment vs. the test.
- `trailingSilence` formula at the boundaries (`input = 0`, input
  exactly on a frame boundary).
- `decode` empty-packet rejection — the only deliberate behaviour break.
- Deferred `could`s, deliberately not done: `setSignal`,
  `setInbandFec`, `setPacketLossPerc`, `setMaxBandwidth`,
  `packetChannels`, `packetBandwidth`, `decodeFec`, caller-memory
  encoder/decoder creation, combined `OpusFileWriter`.

## 4. Stage 2 — Ogg (implemented)

### 4.1 Vendor libogg and build plumbing

- Fetch the libogg 1.3.6 tree at the pinned commit into
  `third_party/ogg`; record the pin (commit + tree identity) the way
  `third_party/opus` is recorded. Keep only what is used: `framing.c`,
  `crctable.h`, `include/ogg/*.h`, and `COPYING` (libogg licence).
- In `build.zig`, add an `addOgg` step (mirroring zigpipe): generate
  `config_types.h` mapping `ogg_int16_t`…`ogg_int64_t`/`ogg_uint*` to
  the `stdint` types; compile `framing.c` with no `HAVE_CONFIG_H`;
  build a static library.
- Generate an `ogg_c` module with the pinned translate-c from the
  libogg headers, alongside the existing `opus_c` module; check that
  the `ogg_*` symbols the wrapper needs are present.
- Modules: `ogg_c` (raw), `ogg` (`src/ogg.zig`, imports `opus` and
  `ogg_c`, links the static libogg), root imports `ogg`. The
  cross-check rebuilds the `ogg` module per SIMD variant like it does
  for `opus`; the aarch64 wrapper compile check includes it. Register
  a `tests/ogg.zig` test module in the host `test` step.

### 4.2 Sources

```zig
pub const Source = struct {
    ctx: *anyopaque,
    size: u64,
    readAt: *const fn (ctx: *anyopaque, buf: []u8, offset: u64) anyerror!usize, // 0 = end
};

pub const FileSource = struct {
    // caller-kept; init(io, file) stats the file once and keeps the
    // size; non-regular files (e.g. pipes) are an error.
    pub fn init(io: std.Io, file: std.Io.File) !FileSource;
    pub fn source(self: *FileSource) Source; // readAt via File.readPositional
};

pub const SliceSource = struct {
    data: []const u8,
    pub fn source(self: *SliceSource) Source; // readAt copies out of the slice
};
```

- `readAt` returns `0` only when `offset >= size`. A short read
  (`0` before the end) and any `readPositional` failure are errors.
- `PacketReader` owns a 64 kB refill buffer; sequential reads go
  through `readAt` at a running offset, page jumps use `readAt` at an
  absolute offset. Both are plain `readAt` calls: no separate
  sequential API, no conflation of error and EOF.

### 4.3 `ogg.Writer` (internal: `src/ogg_writer.zig`)

```zig
pub const Writer = struct {
    pub fn init(alloc: std.mem.Allocator, options: Options) !Writer;
    pub fn writeHeaders(self: *Writer, out: *std.Io.Writer) !void;
    pub fn writePacket(self: *Writer, out: *std.Io.Writer, packet: []const u8) !void;
    pub fn flush(self: *Writer, out: *std.Io.Writer) !void;
    pub fn finish(self: *Writer, out: *std.Io.Writer, total_samples: u64) !void; // 48 kHz
};
```

- **Options:** `channels`, `input_sample_rate` (informational),
  `pre_skip` (48 kHz samples), `serial` (caller-chosen, for
  reproducible tests), `comments`, `max_page_ms` (default 1000),
  `output_gain` (Q8, default 0).
- **Headers (RFC 7845):** `OpusHead` alone on the first page (BOS,
  granule 0, mapping family 0); `OpusTags` starts on the second page
  and ends it (granule 0); audio starts on a new page. Vendor is
  `versionString()`; comments are caller-supplied.
- **libogg rules (from §2):** check **every** `ogg_stream_packetin`
  return — on allocation failure libogg clears the whole stream and a
  later `ogg_stream_flush` returning 0 would look like "nothing left".
  `ogg_stream_flush` is called in a loop until it returns 0.
- **Time-based paging:** libogg's `ogg_stream_pageout` decides by
  bytes (4096), which is more than a second at 24 kbit/s and worse
  with DTX. The writer counts the duration of packets it has
  submitted (via `packetSamples(packet, 48000)`) and calls
  `ogg_stream_flush` when `max_page_ms` has elapsed since the last
  page. After a crash, at most `max_page_ms` of audio is missing.
- **Hold-back:** the newest packet is copied into an owned pending
  buffer at `init` and only submitted on the next `writePacket` or
  `finish`. `flush` therefore never strands the end-of-stream page.
  DTX 1-byte packets are submitted like any other; a 0-byte packet is
  `BadArg`.
- **Bounded memory:** allocations in `init` (pending packet, page
  staging, header scratch, comment storage) and `writeHeaders`
  only — never per packet. Errors, never panics.
- **`finish`:** validates *before* writing: a held packet must exist,
  and `pre_skip + total_samples` must lie inside the held packet
  (at or after the end of the packets already submitted, strictly
  before the held packet's end). Then the held packet is submitted
  with the trimmed granule and the EOS flag, and flushed. After
  `finish`, further writes are `InvalidState`.

### 4.4 `ogg.PacketReader` (internal: `src/ogg_reader.zig`)

Built on `Source` + libogg `ogg_sync`/`ogg_stream`; `Reader` (below)
builds on this. It owns the source, the 64 kB buffer and the page
jump; it decodes nothing.

```zig
pub const Packet = struct {
    data: []const u8,   // valid until the next call
    start: i64,         // 48 kHz samples; negative during the pre-skip
    samples: u32,       // full length of the packet
    trim_end: u32,      // samples to drop at the end of the stream
    lost_before: u64,   // missing samples before this packet, 0 = none
};
pub fn next(self: *PacketReader) Error!?Packet; // null = end
```

- **Init:** read `OpusHead`/`OpusTags` through libogg, validate:
  not Ogg → `NotOgg`; Ogg without Opus → `NoOpus`; Opus version ≠ 1
  → `UnsupportedVersion`; channels > 2, or mapping family other than
  0 and single-stream family 1 → `UnsupportedChannelLayout`.
  Other streams in the same file are ignored. With no pre-skip offset
  assumption: positions count from the first sample of the stream
  (a non-zero first granule is fine).
- **Positions:** a page only gives the granule of its last packet.
  Collect the page's packets and count **backwards** from that
  granule to assign each packet a start. Pages with granule −1 prove
  that no packet ended on them: hold the completed packets until a
  page with a real granule arrives, then count back through all of
  them. On the **end-of-stream page** the granule is already trimmed,
  so count **forwards** from the previous page and put the difference
  on the last packet as `trim_end`.
- **Gaps:** `ogg_stream_packetout` returning `-1` means a hole. The
  next packet's `lost_before` is the granule difference between the
  end of the last delivered packet and the start of the next one.
  A 0-byte packet is treated as lost the same way.
- **Bounds:** check `ogg_sync_buffer` for NULL. Enforce the Opus
  packet maximum (8192 bytes). Before the audio starts, skip pages
  that belong to an oversized header packet (cover art in tags) by
  not feeding them to `ogg_stream_pagein` at all — that stops
  libogg's packet buffer growing without limit.
- **End:** `null` is the normal end, also for a recording cut off by
  a crash (no EOS, possibly a partial last page): play up to the last
  complete page. A read error is always an error, never `null`.
- **Jump:** after a jump, `ogg_sync_reset` + `ogg_stream_reset`;
  header state (head/tags/serial/pre-skip) is retained.

### 4.5 `ogg.Reader`

- `init(alloc, source, .{})` — builds a `PacketReader` and a
  48 kHz `Decoder` with the header's channels; `setGain(output_gain)`
  if the header carries one.
- `head()` / `tags()` accessors (channels, pre-skip, input rate,
  output gain; vendor and comments — oversized tags are capped, not
  kept).
- `read(&pcm: []f32) !usize` — decoded interleaved `f32` at 48 kHz,
  any chunk size, `0` at the end. Drops the pre-skip, trims at the
  final granule, conceals `lost_before` gaps (via `concealFloat`) so
  later sound keeps its time. Read errors propagate.
- `duration() !?u64` — last granule minus pre-skip, searched from the
  end of the file by walking backwards in chunks over page headers,
  **matching the stream's serial** (see §2, decision 9). `null` if no
  page with a granule is found.
- `seek(sample: u64)` — exact, in 48 kHz samples. Walk a cached
  page index (built once by probing raw page headers) to a page at
  least 80 ms (3840 samples) before the target, reset the decoder,
  decode and discard up to the target. Sample `n` after a seek must
  be at the same position as sample `n` when reading from the start.
  (Deviation from the original bisection sketch: the linear walk
  over the cached index is simpler, and the index build is once per
  Reader.)
- Chained files: stop at the end of the first stream (documented).

### 4.6 Tests for Stage 2

- **Writer round trip (through `Reader`):** exact length for 0, 1,
  frame−1, frame, frame+1, and several seconds; a click at a known
  sample returns at the same position for 16, 24 and 48 kHz input;
  headers parsed back; a page at least every `max_page_ms`; a packet
  longer than one page; a page where no packet ends.
- **Interop (gated on the tools being present, not in the default
  suite):** `opusinfo` reports no warnings; `opusdec` and `ffmpeg`
  play the files with the right duration; files made by `opusenc`
  and `ffmpeg` are readable.
- **Reader:** seek to many positions and compare against reading
  from the start; cut a file at every byte of its last pages — it
  plays up to the last complete page; random byte changes and a
  deterministic fuzz loop — no crash, no endless loop, bounded
  memory; `std.testing.allocator` plus an allocator that fails at
  every allocation in turn.

### 4.7 Risks

- libogg's packetin/flush failure modes (§4.3); a page with granule
  −1; oversized tag packets (§4.4); serial confusion in `duration()`
  on chained files (§4.5); `config_types.h` mistakes (wrong integer
  widths would corrupt the CRC); translate-c coverage of the libogg
  headers.

## 5. Sequencing and gates

1. Stage 1 — done; reviewer signs off on §3.4.
2. Stage 2 in order: vendor libogg + build plumbing → `ogg.Writer`
   → `ogg.PacketReader` → `ogg.Reader` → Stage-2 tests. Each step
   must keep `zig build`, `zig build test`, `zig build examples`
   and `zig build cross-check` green.
3. The owner tags `0.17.1-1.6.1` once both stages are done.
