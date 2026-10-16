# Baseline — libopus 1.5.2 (A/B reference for the 1.6.1 re-pin)

Purpose: freeze the measured behavior of the 1.5.2 build so the 1.6.1
re-pin (owner decision D-A) can be A/B-compared against this document.
Any value below that changes after the migration must be attributed to
the version change or to a test change - never silently absorbed.

## Identity

- Baseline state: the commit tagged **`baseline-1.5.2`**
- Date: 2026-10-16
- libopus: **1.5.2**, `opus-1.5.2.tar.gz`,
  SHA-256 `65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`
- translate_c: **2.0.1**,
  `translate_c-2.0.1-Q_BUWmpOBwCIhy--up1q6cl3OlIQE86iJU8R-bZ01aPj`,
  commit `4f5ad374e50d1a98d3da79fa5d3bda9949103bf7`
- Zig: **0.17.0**
- Host: AMD Ryzen 7 8700G (Zen 4, AVX-512 capable), 16 cores,
  Linux 6.18.50, x86_64
- Test signal (all checks): 1 s, 440 Hz, stereo, 48 kHz, amplitude 10000,
  20 ms frames (960 samples/frame, 50 frames), 32 kbps,
  `OPUS_APPLICATION_AUDIO`
- All x86 numbers below are Debug builds on the host.

## P2.1 — required rows, measured at the baseline commit

### x86_64 variants (`zig build cross-check`)

| Variant | SIMD level | Objects | ENC_HASH | DEC_HASH | T7 max_diff | T8 SNR (dB) | T8 Δ vs ref (dB) | T1 | T3 | T3-ext |
|---|---|---|---|---|---|---|---|---|---|---|
| baseline (default) | SSE2 | 135 | `91cd580bbcb73068` | `a6a83aba6d2e4378` | 1 | 20.87 | 0.01 | OK | OK | OK |
| v2 (`-Dcpu=x86_64_v2`) | SSE4.1 | 141 | `91cd580bbcb73068` | `a6a83aba6d2e4378` | 1 | 20.87 | 0.01 | OK | OK | OK |
| v3 (`-Dcpu=x86_64_v3`) | AVX2 | 144 | `28fafeabfbc7ab01` | `30db905bda6b4b53` | 1 | 20.88 | 0.02 | OK | OK | OK |
| v4 (`-Dcpu=x86_64_v4`) | AVX2 (v4→v3, X4) | 144 | `28fafeabfbc7ab01` | `30db905bda6b4b53` | 1 | 20.88 | 0.02 | OK | OK | OK |
| reference (`-Dsimd=off`) | none | 132 | `fd2a381708e56dea` | `330bde046261e435` | 0 | 20.86 | 0.00 | OK | OK | OK |

Active thresholds: T7 max_diff ≤ 8; T8 Δ ≤ 1.00 dB. T1 = nm
required/forbidden symbol set + `ldd` static linkage; T3 = C example vs
Zig harness hashes; T3-ext = external `zig cc` consumer against the
variant archive.

Note: v4's hashes are byte-identical to v3's, confirming the X4 fallback
(v4→v3 SIMD level) at the byte level, not just at the source level.

### Host suite (`zig build test`)

- 12/12 pass.
- T2 (round trip, both channels): lookahead=312, max int16 diff=3075,
  SNR=20.87 dB; thresholds max diff ≤ 4000, SNR ≥ 15.0 dB.
- T1: level selection (baseline→sse2, v2→sse4_1, v3→avx2, v4→avx2,
  aarch64→neon) + DRED-disabled runtime check.
- T4: invalid sample rate, invalid channel count, disallowed frame size,
  undersized decode buffer, pcm length not a multiple of channels,
  corrupt packet (→ `InvalidPacket`), empty packet (→ PLC, 960 samples).
- T6: determinism (two passes, equal packet and PCM hashes).

### C example (host baseline, `./zig-out/bin/opus_c_example`)

```
ENC_HASH=91cd580bbcb73068
DEC_HASH=a6a83aba6d2e4378
LOOKAHEAD=312
DECODED_SAMPLES=48000
```

### aarch64 (compile/link only)

- NEON build: 138 objects (132 core + 6 NEON): `celt_neon_intr.o`,
  `pitch_neon_intr.o`, `biquad_alt_neon_intr.o`,
  `LPC_inv_pred_gain_neon_intr.o`, `NSQ_del_dec_neon_intr.o`, `NSQ_neon.o`.
- `-Dsimd=off`: 132 objects.
- `zig build aarch64-check -Dtarget=aarch64-linux-gnu`: 5/5 (AArch64
  machine type, 6 NEON objects, required symbols, forbidden symbol set,
  static linkage / no NEEDED libopus).

### Archive hygiene

- Installed Debug `libopus.a`: **0** undefined `__ubsan_*` references.
- External consumer (`c/external_consumer.c`, `zig cc`, outside the build
  graph): links and runs - `external consumer ok enc=3 dec=960
  version=libopus 1.5.2` (a foreign toolchain, gcc, also works).
- UBSan opt-in: `zig build -Dubsan` produces a non-installed
  `libopus_ubsan.a` (922 `__ubsan_*` references - instrumented as
  intended); nothing installed, no tests run (1.5.2 has known UBSan
  findings, all fixed upstream in 1.6.x).

## P2.2 — reviewer cross-check numbers (REVIEW.md, round 2)

The reviewer's independent cross-check numbers match the P2.1 rows
exactly: T7 max_diff 1/1/1/1/0; T8 SNR 20.87/20.87/20.88/20.88/20.86 dB;
T8 Δ 0.01/0.01/0.02/0.02/0.00 dB.

## Regeneration

```sh
zig build test                 # host suite (12 tests)
zig build cross-check          # this file's variant table
./zig-out/bin/opus_c_example   # C example hashes
zig build -Dtarget=aarch64-linux-gnu
zig build aarch64-check -Dtarget=aarch64-linux-gnu
zig build -Dubsan              # instrumented, non-installed archive
```

## Migration checklist (the 1.6.1 re-pin - doc/plan-1.6.1.md M1-M8)

This checklist is a subset of doc/plan-1.6.1.md §11 (acceptance
criteria); §11 is authoritative.

- [ ] New tarball + SHA-256 recorded from tool output (`sha256sum` /
      `zig fetch`), never hand-written.
- [ ] `build/sources.zig` re-derived against the 1.6.1 tree (S3); the
      build-time accounting check must pass.
- [ ] ENABLE_HARDENING defined (decision D9 in doc/REPORT.md).
- [ ] Full matrix above re-run; every row diffed against this document;
      deltas explained or investigated.
- [ ] A/B delta recorded in doc/REPORT.md.
- [ ] translate-c probe re-run against the 1.6.1 headers regardless of the
      pin (plan M4.1/M4.2): 1.6.1 renamed __opus_check_* -> opus_check_*,
      which is the C3 surface. 2.0.2 already probed green by the reviewer
      (plan M4.3) -> adopt it.
