# zopus

Static `libopus` 1.5.2 built with the Zig 0.17 build system, wrapped for
Zig and linked statically for C. See `doc/plan.md` (spec v1.2) and
`doc/REPORT.md` (final work report).

## Versions and hashes

| Dependency | Version | Hash |
|---|---|---|
| libopus (vendored, unmodified) | 1.5.2 | SHA-256 `65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1` (tarball, downloads.xiph.org) |
| translate-c (package) | 2.0.1 | `translate_c-2.0.1-Q_BUWmpOBwCIhy--up1q6cl3OlIQE86iJU8R-bZ01aPj` (pinned in `build.zig.zon`, commit `4f5ad374e50d1a98d3da79fa5d3bda9949103bf7`) |
| Zig | 0.17.0 | host toolchain |

The vendored tree in `third_party/opus/` is byte-identical to the pinned
1.5.2 archive (verified with `diff -r` against a fresh extraction).

## Build

```sh
zig build                          # host x86_64, baseline CPU, runs tests
zig build test                     # just the Zig tests for the current config
zig build -Dcpu=x86_64_v2          # SSE4.1 kernels
zig build -Dcpu=x86_64_v3          # AVX2 kernels
zig build -Dcpu=x86_64_v4          # AVX2 kernels (v4 falls back to the v3 level, X4)
zig build -Dsimd=off               # reference build, no SIMD kernels
zig build -Dtarget=aarch64-linux-gnu   # aarch64, NEON intrinsics (compile/link only)
zig build aarch64-check -Dtarget=aarch64-linux-gnu  # automated aarch64 artifact evidence
zig build cross-check              # all x86 variants + reference, T1/T3/T3-ext/T7/T8
zig build -Dubsan                  # UBSan-instrumented, non-installed archive (CI)
```

Outputs: `zig-out/lib/libopus.a`, `zig-out/bin/opus_c_example`, and the
installed public headers (`zig-out/include/opus/*.h`).

The default build also compiles and runs `c/external_consumer.c`
against the library archive - outside the build graph, the way a real C
consumer would link it (gcc works too; `zig cc` is used because it is
guaranteed to be present). This guards against the shipped archive
requiring a sanitizer runtime (upstream C code is not UBSan-clean, so the
installed library is built with `sanitize_c = .off`). `zig build -Dubsan`
produces a UBSan-instrumented, non-installed `libopus_ubsan.a` for CI.

Measured 1.5.2 values are frozen in `doc/BASELINE-1.5.2.md` (git tag
`baseline-1.5.2`) as the A/B reference for the 1.6.1 re-pin.

### x86 SIMD level selection (X1/X4)

Compile-time only; no runtime dispatch. Selected from the Zig CPU model:

| CPU model | SIMD level | kernels added |
|---|---|---|
| baseline (default) | SSE2 | `celt/x86/{pitch_sse,pitch_sse2,vq_sse2}.c` (no extra flags; SSE2 is x86_64 baseline) |
| `x86_64_v2` | SSE4.1 | + 6 SSE4.1 kernels |
| `x86_64_v3` | AVX2 | + 3 AVX2 kernels (`-mavx2 -mfma -mavx`) |
| `x86_64_v4` | AVX2 | same as v3 — **v4 falls back to the v3 level** (X4): v4 adds AVX-512, which libopus 1.5.2 has no kernels for, so the highest usable level is AVX2 |
| `-Dsimd=off` | none | core only (reference build) |

aarch64 always uses the NEON intrinsics group (6 files).

### Excluded functionality

Multistream, projection, custom modes, fixed-point SILK, NE10, DRED/OSCE
(DNN deep PLC), the RTCD runtime-dispatch maps, and 32-bit ARM assembly
are not built. Note what remains by necessity of libopus 1.5.2's layout:
the `opus_dred_*` API stubs (inert no-ops), the repacketizer internals
(hard dependency of the encoder), and the celt-level
`opus_custom_mode_create`/`opus_custom_encoder_ctl`/
`opus_custom_decoder_ctl` functions (defined in the core translation
units); the `CUSTOM_MODES`-gated `opus_custom_encoder/decoder_create`
entry points are absent. The full per-file accounting with reasons is in
`build/sources.zig`; a build-time check fails if any `.c`/`.s` file in the
tree is unaccounted for. See `doc/REPORT.md` (D2) for details.

## Measured values and thresholds

Test signal: 1 s, 440 Hz, stereo, 48 kHz, amplitude 10000, 20 ms frames,
32 kbps (see `tests/signal.zig`). Measured on the x86 host
(AMD Ryzen 7 8700G, AVX-512 capable).

| Check | Measured | Final threshold |
|---|---|---|
| T2 round trip (host, both channels) | lookahead=312, max int16 diff=3075, SNR=20.87 dB | max diff ≤ 4000 (measured + ~30%), SNR ≥ 15.0 dB |
| T7 decoder tolerance (cross-check) | max diff: baseline/v2/v3/v4 = 1, reference = 0 | ≤ 8 |
| T8 encoder quality (cross-check) | SNR 20.86–20.88 dB; max delta vs reference 0.02 dB | ≤ 1.00 dB |

`ENC_HASH`/`DEC_HASH` of the C example and the Zig harness (FNV-1a 64-bit,
hex, lower-case) agree for every variant:
`ENC_HASH=91cd580bbcb73068`, `DEC_HASH=a6a83aba6d2e4378`,
`LOOKAHEAD=312`, `DECODED_SAMPLES=48000`.

## Using the Zig wrapper

```zig
const opus = @import("zopus"); // src/root.zig re-exports src/opus.zig

var enc = try opus.Encoder.init(48000, 2, .audio);
defer enc.deinit();
try enc.setBitrate(32_000);
const pkt = try enc.encode(pcm, out_buf);

var dec = try opus.Decoder.init(48000, 2);
defer dec.deinit();
const n = try dec.decode(pkt, pcm_out); // frames decoded
```

Errors map 1:1 from libopus codes (`BadArg`, `BufferTooSmall`,
`InternalError`, `InvalidPacket`, `Unimplemented`, `InvalidState`,
`AllocFail`); unknown negative codes fall back to `InternalError`. The
wrapper validates input before calling C and never panics on bad input.

## Tests

- `zig build` (or `zig build test`) runs the host suite: T1 level
  selection, T1 DRED-disabled runtime check, T2 round trip (both
  channels), T4 invalid input (bad sample rate, bad channel count,
  disallowed frame size, undersized decode buffer, non-multiple-of-
  channels pcm, corrupt packet, empty-packet PLC), T6 determinism - 12
  tests.
- `zig build cross-check` builds all five x86 variants (baseline, v2, v3,
  v4, reference) plus a runner that performs T1 artifact checks (nm
  required/forbidden symbols, `ldd` static linkage), T3 (C example vs Zig
  hashes), T3-ext (external `zig cc` consumer per variant), T7 (decoder
  tolerance), and T8 (encoder quality).