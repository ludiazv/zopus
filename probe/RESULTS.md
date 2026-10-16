# Translate-c probe (spec 1A)

Probe for the newest `translate_c` release with major version >= 2 that
translates libopus 1.5.2's public header correctly for Zig 0.17.0.

## Candidate list

Repository: `git+https://codeberg.org/ziglang/translate-c` (the official
package URL from the Zig 0.17.0 release notes; spec B-0 — see work report).
Package name: `translate_c`.

Released versions with major >= 2, newest first (from the repository tags):

| # | tag | commit | date |
|---|-----|--------|------|
| 1 | 2.0.1 | 4f5ad374e50d1a98d3da79fa5d3bda9949103bf7 | 2026-10-10 |
| 2 | 2.0.0 | (not tested — 2.0.1 already passed; spec 1A selects the newest passing version) | 2026-10-02 |

Version 1.0.0 exists but is not tested (major < 2; spec 1A requires
approval to test versions below 2).

## Per-candidate procedure (as executed)

1. `zig fetch --save "git+https://codeberg.org/ziglang/translate-c#2.0.1"`
   in this directory. Hash taken from the tool output (never written by
   hand):
   `translate_c-2.0.1-Q_BUWmpOBwCIhy--up1q6cl3OlIQE86iJU8R-bZ01aPj`
2. Fresh global cache per run: `ZIG_GLOBAL_CACHE_DIR=/tmp/probe-cache-2.0.1-<arch>`
   and `rm -rf .zig` between candidates.
3. `zig build probe -Dtarget=x86_64-linux-gnu` and
   `zig build probe -Dtarget=aarch64-linux-gnu` (compile-only; nothing runs).
4. C3: inspected the emitted `opus_c.zig` for the `OPUS_SET_BITRATE` macro.
5. C4: the `probe` step includes a `cmp` of two independent translations.
6. C5: translator warnings (`.warnings = .show`) are printed to the build
   output and recorded below.

## Checks

- **C1** `c1_small` test compiles (typedef'd struct, enum, int32 constant,
  function, function-like macro).
- **C2** `c2_opus` test compiles (OPUS_OK, OPUS_APPLICATION_AUDIO,
  OPUS_SET_BITRATE_REQUEST, opus_encoder_create, opus_encode,
  `*OpusEncoder`, `*OpusDecoder`).
- **C3** `OPUS_SET_BITRATE(x)` absent from the output or does not break
  compilation.
- **C4** two translations of opus.h are byte-identical.
- **C5** no translator warning about any C2 symbol.

## Results

Zig version: 0.17.0
Date: 2026-10-14

| candidate | hash (from `zig fetch`) | C1 x86_64 | C1 aarch64 | C2 x86_64 | C2 aarch64 | C3 x86_64 | C3 aarch64 | C4 x86_64 | C4 aarch64 | C5 x86_64 | C5 aarch64 |
|-----------|-------------------------|-----------|------------|-----------|------------|-----------|------------|-----------|------------|-----------|------------|
| 2.0.1 | translate_c-2.0.1-Q_BUWmpOBwCIhy--up1q6cl3OlIQE86iJU8R-bZ01aPj | PASS | PASS | PASS | PASS | PASS* | PASS* | PASS | PASS | PASS | PASS |

\* C3 detail: `OPUS_SET_BITRATE(x)` is present in the output, translated as
`pub inline fn OPUS_SET_BITRATE(x: anytype) @TypeOf(__opus_check_int(x))`.
It does not break compilation, so C3 passes. Note: the translation is
semantically incomplete (the macro body is just the range check; it does not
encode the request code). The wrapper therefore never calls the translated
macro and constructs the `OPUS_SET_BITRATE_REQUEST` (4002) value directly.

### Warnings

- 2.0.1, x86_64-linux-gnu: none (build output empty, exit 0).
- 2.0.1, aarch64-linux-gnu: none (build output empty, exit 0).

### Selection

**2.0.1** (commit 4f5ad374e50d1a98d3da79fa5d3bda9949103bf7) — the newest
candidate, passing C1-C5 on both targets. Pinned in the main
`build.zig.zon` via `zig fetch --save`.