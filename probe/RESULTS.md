# Translate-c probe (spec 1A) — libopus 1.6.1 headers, translate-c 2.0.2

Probe for the newest `translate_c` release with major version >= 2 that
translates libopus **1.6.1**'s public header correctly for Zig 0.17.0
(migration milestone M4, doc/plan-1.6.1.md). Supersedes the 1.5.2 probe
of 2026-10-14 (kept at the bottom of this file as history).

## Candidate list

Repository: `git+https://codeberg.org/ziglang/translate-c` (the official
package URL from the Zig 0.17.0 release notes; spec B-0). Package name:
`translate_c`.

Released versions with major >= 2, newest first (from the repository
tags, Codeberg API, checked 2026-10-16):

| # | tag | commit | date |
|---|-----|--------|------|
| 1 | 2.0.2 | c11030012dc325d446474d17b78c242fd1d622ec | 2026-10-15 |
| 2 | 2.0.1 | 4f5ad374e50d1a98d3da79fa5d3bda9949103bf7 | 2026-10-10 |
| 3 | 2.0.0 | (not tested — 2.0.2 already passed; spec 1A selects the newest passing version) | 2026-10-02 |

Version 1.0.0 exists but is not tested (major < 2; spec 1A requires
approval to test versions below 2).

**Provenance trap (measured):** `zig fetch --save
"git+https://codeberg.org/ziglang/translate-c?ref=2.0.2"` did **not**
resolve to the tag's commit — it resolved to the default-branch HEAD
(commit 15533efb04bcc6491d6f6864b7e8a2a2913c9bc0, whose build.zig.zon
still says version 0.0.0). The pin is therefore recorded by commit SHA:
`git+https://codeberg.org/ziglang/translate-c#c11030012dc325d446474d17b78c242fd1d622ec`.
Codeberg tag `2.0.2` is annotated tag object
901abccd362f364aff2b1fc713f3d30c12d322cb pointing at commit
c11030012dc325d446474d17b78c242fd1d622ec (tag → commit verified via the
Codeberg API).

## Per-candidate procedure (as executed)

1. `zig fetch --save
   "git+https://codeberg.org/ziglang/translate-c#c11030012dc325d446474d17b78c242fd1d622ec"`
   in this directory. Hash taken from the tool output (never written by
   hand): `translate_c-2.0.2-Q_BUWvBNBwBgPKQJPblip6M7AHNK_IPNPmyv4rSIQMQc`
   — matches the reviewer's independent measurement (plan M4.3).
2. Cold cache: `rm -rf .zig-cache` before each target's run.
3. `zig build -Dtarget=x86_64-linux-gnu` and
   `zig build -Dtarget=aarch64-linux-gnu`. The `probe` step runs C1, C2
   (test binaries), C3 (awk over the emitted module) and C4 (cmp of two
   independent translations).
4. **C3 is automated (M4.4):** an awk pass over the emitted `opus_c.zig`
   asserts, with its exit code, (a) zero `__opus_check` remnants,
   (b) at least one `opus_check_` reference, (c) exactly one
   `pub inline fn OPUS_SET_BITRATE` line; it prints the counts.
5. **C5 is automated (M4.4):** all Translator instances use
   `.warnings = .@"error"` (→ `-Werror`), so any translator warning
   fails the probe build. No separate warning inspection is needed.

## Checks

- **C1** `c1_small` test compiles and runs (typedef'd struct, enum,
  int32 constant, function, function-like macro).
- **C2** `c2_opus` test compiles and runs (OPUS_OK,
  OPUS_APPLICATION_AUDIO, OPUS_SET_BITRATE_REQUEST, opus_encoder_create,
  opus_encode, `*OpusEncoder`, `*OpusDecoder`).
- **C3** (wording updated for 1.6.1, M4.2) the emitted module uses the
  renamed type-check macros: 1.6.1 renamed `__opus_check_*` →
  `opus_check_*` ("Fix use of reserved identifiers"). The emitted
  `OPUS_SET_BITRATE` must be `pub inline fn OPUS_SET_BITRATE(x: anytype)
  @TypeOf(opus_check_int(x)) {...}`. The D5 workaround (wrapper and C
  example use `OPUS_SET_BITRATE_REQUEST` + `opus_encoder_ctl`, never the
  translated macro) is still required and still correct: the macro still
  expands to a typed expression rather than a usable CTL argument pair.
- **C4** two translations of opus.h are byte-identical.
- **C5** no translator warning (enforced with `-Werror`).

## Results

Zig version: 0.17.0
Date: 2026-10-16
Headers: `third_party/opus/include/opus.h` from opus-1.6.1.tar.gz
(SHA-256 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1)

| candidate | hash (from `zig fetch`) | C1 x86_64 | C1 aarch64 | C2 x86_64 | C2 aarch64 | C3 x86_64 | C3 aarch64 | C4 x86_64 | C4 aarch64 | C5 x86_64 | C5 aarch64 |
|-----------|-------------------------|-----------|------------|-----------|------------|-----------|------------|-----------|------------|-----------|------------|
| 2.0.2 | translate_c-2.0.2-Q_BUWvBNBwBgPKQJPblip6M7AHNK_IPNPmyv4rSIQMQc | PASS | PASS | PASS | PASS | PASS | PASS | PASS | PASS | PASS | PASS |

C3 automated output (identical on both targets, cold cache):

```
C3: opus_check_ lines=105, __opus_check remnants=0, OPUS_SET_BITRATE shape lines=1
```

The 105 `opus_check_` lines and 0 `__opus_check` remnants match the
reviewer's independent measurement (plan M4.3) exactly.

### Warnings

- 2.0.2, x86_64-linux-gnu: none (`-Werror` active; build exit 0).
- 2.0.2, aarch64-linux-gnu: none (`-Werror` active; build exit 0).

### Selection

**2.0.2** (commit c11030012dc325d446474d17b78c242fd1d622ec) — the newest
candidate, passing C1-C5 on both targets against the 1.6.1 headers.
Pinned in the main `build.zig.zon` and in this directory's
`build.zig.zon` via `zig fetch --save`. **2.0.1** remains documented as
the fallback (it passed the same checks against the 1.5.2 headers; see
history below).

---

## History — 1.5.2 probe (2026-10-14, superseded)

The original probe (spec v1.2 §1A) selected **2.0.1** (commit
4f5ad374e50d1a98d3da79fa5d3bda9949103bf7, hash
`translate_c-2.0.1-Q_BUWmpOBwCIhy--up1q6cl3OlIQE86iJU8R-bZ01aPj`)
against the libopus 1.5.2 headers: C1-C5 PASS on x86_64 and aarch64,
no warnings. C3 detail at the time: `OPUS_SET_BITRATE(x)` translated as
`pub inline fn OPUS_SET_BITRATE(x: anytype) @TypeOf(__opus_check_int(x))`
— semantically incomplete (the macro body is just the range check; it
does not encode the request code), which is why the wrapper never calls
the translated macro (D5). C3/C5 were manual inspections at the time;
they are automated in `build.zig` since M4.4.