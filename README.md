<p align="center"><img src="logo.svg" alt="zopus — the iguana on the staff" width="180"></p>

# zopus

A static **libopus 1.6.1**, built from the unmodified upstream source
with the **Zig 0.17** build system, wrapped for Zig and shipped as a
plain C archive for everything else.

What you get:

- `libopus.a` — a static library you can link from C, Zig, or anything
  that speaks C. No shared library, no install step, nothing to go
  missing at load time.
- A **Zig wrapper** with a type-safe, error-handling API. It validates
  input before calling C and never panics on bad input.
- **Vendored, pinned source.** `third_party/opus/` is byte-identical to
  the official 1.6.1 tarball (SHA-256-verified), and the build derives
  the package version from that tree — nothing is typed by hand.
- **Tests that measure**, not just run: round-trip SNR, determinism,
  decoder tolerance across SIMD levels, and version-pinned golden
  hashes.

The deep documentation lives in `doc/`: `plan.md` (the spec),
`plan-1.6.1.md` (the migration plan), `REPORT.md` (the work report,
including the 1.5.2 → 1.6.1 A/B delta), and `BASELINE-1.5.2.md` (the
frozen 1.5.2 state, git tag `baseline-1.5.2`).

## Using it

### From Zig

Add zopus as a path dependency in your `build.zig.zon` (a hosted copy
works the same way with `.url`/`.git`):

```zig
.zon = .{
    .name = "myapp",
    .version = "0.1.0",
    .dependencies = .{
        .zopus = .{ .path = "../zopus" },
    },
};
```

Wire the module into your executable:

```zig
const zopus_mod = b.dependency("zopus", .{}).module("zopus");
exe.root_module.addImport("zopus", zopus_mod);
```

That's the whole link story: the module carries the static library with
it, so anything that imports `zopus` links `libopus` automatically
(libc included, where needed). No manual `linkLibrary` calls.

`zopus` is the only supported entry point. The `opus` wrapper module
and the generated `opus_c` binding are private: the root build does not
re-export them, and importing either from a consumer fails by design.

Encode and decode:

```zig
const std = @import("std");
const opus = @import("zopus");

pub fn main() !void {
    var enc = try opus.Encoder.init(48000, 2, .audio);
    defer enc.deinit();
    try enc.setBitrate(32_000);

    var pkt_buf: [4000]u8 = undefined;
    const pcm = ...; // []const i16, 48 kHz, 2 channels,
                     // 960 samples per channel (one 20 ms frame)

    const pkt = try enc.encode(pcm, &pkt_buf); // one Opus packet

    var dec = try opus.Decoder.init(48000, 2);
    defer dec.deinit();
    var pcm_out: [960 * 2]i16 = undefined;
    const n = try dec.decode(pkt, &pcm_out);   // n = decoded frames
}
```

Things to know about the API:

- **Sample rates:** 8/12/16/24/48 kHz. 96 kHz returns `BadArg` — the
  1.6.1 QEXT extension is not enabled in this build.
- **Frame size:** 2.5/5/10/20/40/60/80/100/120 ms of samples per
  channel, scaled by the sample rate (`rate × ms / 1000`; use
  `FrameDuration.frameSamples`). 960 samples per channel at 48 kHz
  (20 ms) is the usual choice. `encodeFloat`/`decodeFloat` mirror the
  `i16` paths for interleaved `f32`.
- **Errors** map 1:1 from the libopus codes: `BadArg`,
  `BufferTooSmall`, `InternalError`, `InvalidPacket`, `Unimplemented`,
  `InvalidState`, `AllocFail`. Unknown negative codes fall back to
  `InternalError`.
- **Application** maps 1:1 to the C constants, including the 1.6.1
  additions `.restricted_silk` (2052) and `.restricted_celt` (2053).
- **No framing.** The wrapper does one frame of PCM in, one packet out,
  and one packet in, one frame out. Carrying the packets — Ogg, your own
  container, whatever — is your job. `examples/wavopus` shows one
  complete, working way.

### From C

Link the archive, include the headers, done:

```sh
zig build   # in the zopus repo: produces zig-out/lib/libopus.a and zig-out/include/opus/
gcc myapp.c -I zopus/zig-out/include zopus/zig-out/lib/libopus.a -o myapp
```

The repo's own `c/main.c` and `c/external_consumer.c` are exactly this,
and the default build compiles and runs them against the fresh archive
on every build — that's the guard against the shipped archive secretly
needing a sanitizer runtime.

### The wavopus example

`examples/wavopus/` is a small standalone CLI that shows the whole
picture end to end: read a 16-bit PCM WAV, resample to 48 kHz when
needed, encode into a `.zop` file, decode back, write a WAV.

```sh
cd examples/wavopus
zig build            # builds the wavopus CLI (and runs its tests with `zig build test`)
zig-out/bin/wavopus encode in.wav out.zop -b 32
zig-out/bin/wavopus decode out.zop back.wav
```

It consumes zopus as a path dependency, so it doubles as a live
reference for the wiring above, and the root build keeps it honest
(`zig build examples` builds and tests it from the top level). Its
`.zop` format is deliberately trivial — a 16-byte header (magic,
pre-skip, rate, channels, reserved byte) followed by `[u32
little-endian length][packet bytes]`, repeated — so you can see
exactly where the codec's raw packets go, including the pre-skip that
keeps a WAV→WAV round trip sample-aligned (it is recorded in 48 kHz
samples and scaled to the decode rate, so a 24 kHz or 8 kHz decode
lines up too). It is not Ogg/Opus (hence the extension): a real
product would write Ogg, which carries the same pre-skip in its
header.

### Ogg/Opus (`ogg`)

`zopus.ogg` adds the Ogg container on top of the codec: `ogg.Writer`
encodes packets into an RFC 7845 file (OpusHead + OpusTags, granule
positions in 48 kHz samples, one page at least once per
`max_page_ms`), and `ogg.Reader` decodes a file back to interleaved
f32 at 48 kHz with pre-skip dropped, the stream end trimmed, and
seeking with an 80 ms run-up. `ogg.PacketReader` exposes the raw
packets with their stream positions (`start`, `samples`, `trim_end`,
`lost_before`) for anything that wants to do its own decoding.
Framing only: the vendored libogg 1.3.6 (`third_party/ogg`,
`framing.c` only) handles page/CRC work behind a generated binding;
no libogg types appear in the public API.

Files are read through a small `ogg.Source` interface (a byte size
plus a positional read); `ogg.FileSource` and `ogg.SliceSource` are
ready-made implementations, and custom sources only need to implement
the interface. Chained files (several Opus streams concatenated) are
read up to the end of the first stream only; later streams are
ignored.

## Versions and hashes

| Dependency | Version | Hash |
|---|---|---|
| libopus (vendored, unmodified) | 1.6.1 | SHA-256 `6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1` (tarball, downloads.xiph.org) |
| translate-c (package) | 2.0.2 | `translate_c-2.0.2-Q_BUWvBNBwBgPKQJPblip6M7AHNK_IPNPmyv4rSIQMQc` (pinned in `build.zig.zon`, commit `c11030012dc325d446474d17b78c242fd1d622ec`) |
| Zig | 0.17.0 | host toolchain |

`translate-c` also pulls in `aro` (Zig's C frontend) transitively; that
entry in `zig-pkg/` is its doing, not ours.

## Building

```sh
zig build                          # host x86_64, baseline CPU, runs the tests
zig build test                     # just the Zig tests for the current configuration
zig build -Dcpu=x86_64_v2          # SSE4.1 kernels
zig build -Dcpu=x86_64_v3          # AVX2 kernels
zig build -Dcpu=x86_64_v4          # AVX2 kernels (v4 falls back to the v3 level, X4)
zig build -Dsimd=off               # reference build, no SIMD kernels
zig build -Dtarget=aarch64-linux-gnu   # aarch64, NEON intrinsics (compile/link only)
zig build aarch64-check -Dtarget=aarch64-linux-gnu  # automated aarch64 artifact evidence
zig build cross-check              # all x86 variants + reference; T1/T3/T3-ext/T7/T8
zig build -Dubsan                  # UBSan-instrumented, non-installed archive (for CI)
```

One rule of thumb: don't run two `zig build` invocations concurrently in
the same worktree and cache — they race on `.zig-cache` and can produce
spurious failures that disappear on a serial rerun. Use separate
clones/worktrees for parallel builds.

Outputs: `zig-out/lib/libopus.a`, `zig-out/bin/opus_c_example`, and the
installed public headers under `zig-out/include/opus/`.

### x86 SIMD level selection (X1/X4)

Compile-time only; there is no runtime dispatch. The level is selected
from the Zig CPU model:

| CPU model | SIMD level | kernels added |
|---|---|---|
| baseline (default) | SSE2 | `celt/x86/{pitch_sse,pitch_sse2,vq_sse2}.c` (no extra flags; SSE2 is the x86_64 baseline) |
| `x86_64_v2` | SSE4.1 | + 6 SSE4.1 kernels |
| `x86_64_v3` | AVX2 | + 3 AVX2 kernels (`-mavx2 -mfma -mavx`) |
| `x86_64_v4` | AVX2 | same as v3 — **v4 falls back to the v3 level** (X4): v4 adds AVX-512, which libopus 1.6.1 has no kernels for, so AVX2 is the highest usable level |
| `-Dsimd=off` | none | core only (reference build) |

aarch64 always uses the NEON intrinsics group (6 files).

### What's not built

Multistream, projection, custom modes, fixed-point SILK, NE10, the DRED
DNN deep-PLC machinery, the OSCE bandwidth-estimation extension, the
QEXT 96 kHz extension, the RTCD runtime-dispatch maps, and 32-bit ARM
assembly are excluded. The 1.6.1 DRED/OSCE/QEXT/RES24 gates are left
undefined in the generated `config.h` (the DRED API stubs remain as
inert no-ops; `ENABLE_HARDENING` is defined, matching the upstream
default — `doc/REPORT.md` D9).

Two surface notes for 1.6.1:

- The 24-bit API (`opus_encode24`, `opus_decode24`) is **exported** by
  the archive, but the Zig wrapper deliberately does not wrap it (owner
  decision W1); consumers can reach it through the generated `opus_c`
  module or the C API. With `ENABLE_RES24` undefined the 24-bit entry
  points fall back to 16-bit processing internally.
- The 1.6.1 encoder CTLs `OPUS_SET_QEXT_REQUEST` /
  `OPUS_SET_OSCE_BWE_REQUEST` exist in the header but return
  `OPUS_UNIMPLEMENTED` in this build (pinned by test T11).

A few symbols remain by necessity of libopus's layout: the inert
`opus_dred_*` stubs, the repacketizer internals (a hard dependency of
the encoder), and the celt-level `opus_custom_*_ctl` functions. The
`CUSTOM_MODES`-gated create/destroy entry points are absent. The full
per-file accounting with reasons is in `build/sources.zig`, and a
build-time check fails if any `.c`/`.s` file in the tree is unaccounted
for. Details: `doc/REPORT.md` D2.

## Measured values and thresholds

Test signal: 1 s, 440 Hz, stereo, 48 kHz, amplitude 10000, 20 ms
frames, 32 kbps (`tests/signal.zig`). Measured on the x86 host (AMD
Ryzen 7 8700G, AVX-512 capable). 1.6.1 values; the frozen 1.5.2 values
are in `doc/BASELINE-1.5.2.md`:

| Check | Measured (1.6.1) | Final threshold |
|---|---|---|
| T2 round trip (host, both channels) | lookahead=312, max int16 diff=3075, SNR=20.60 dB | max diff ≤ 4000 (measured + ~30%), SNR ≥ 15.0 dB |
| T7 decoder tolerance (cross-check) | max diff: baseline/v2/v3/v4 = 1, reference = 0 | ≤ 8 |
| T8 encoder quality (cross-check) | SNR 20.60–20.61 dB; max delta vs reference 0.01 dB | ≤ 1.00 dB |

`ENC_HASH`/`DEC_HASH` (FNV-1a 64-bit, lowercase hex) agree between the
C example and the Zig harness for every variant. Default host
configuration: `ENC_HASH=3a30938d9da32aec`, `DEC_HASH=532ffee0a473b88f`,
`LOOKAHEAD=312`, `DECODED_SAMPLES=48000`. The hashes are **version-
pinned**: PCM is not bit-stable across libopus versions (the 1.5.2
values were `91cd580bbcb73068` / `a6a83aba6d2e4378`), and test T9
asserts the 1.6.1 golden hashes in the default host configuration.
Per-variant hashes are printed by `zig build cross-check` (T3).

## Tests

- `zig build` (or `zig build test`) runs the host suite: T1 level
  selection, T1 DRED-disabled runtime check, T2 round trip (both
  channels), T4 invalid input (bad sample rate, bad channel count,
  disallowed frame size, undersized decode buffer, non-multiple-of-
  channels pcm, corrupt packet, empty packet → `BadArg`), T6
  determinism, T9 version-pinned round trip (golden hashes, default
  host configuration), T10 96 kHz rejected while QEXT is off (encoder
  and decoder), T11 QEXT/OSCE-BWE CTLs return `OPUS_UNIMPLEMENTED`,
  the 1-byte-out truncation pin, and the Stage-1 codec tests (all
  durations at all rates in `i16` and `f32`, mid-stream CTL changes,
  DTX collapse, `reset` preserving settings, `preSkip48k` /
  `trailingSilence`) — 24 tests.
- `zig build cross-check` builds all five x86 variants (baseline, v2,
  v3, v4, reference), runs the full 24-test suite per variant, plus a
  runner that performs T1 artifact checks (nm required/forbidden
  symbols, `ldd` static linkage), T3 (C example vs Zig hashes, printed
  per variant), T3-ext (external `zig cc` consumer per variant), T7
  (decoder tolerance), and T8 (encoder quality).
