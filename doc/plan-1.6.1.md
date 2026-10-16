# Spec v1.3 (migration): libopus 1.5.2 → 1.6.1

**Migration complete (2026-10-16).** M1-M8 landed as commits
`e931d50` (M1) → `f42d8c1` (M2) → `e355ece` (M3) → `b915f17` (M4) →
`4b96c94` (M5) → `e6a1ca3` (M6) → M7/M8 (docs + bundled fixes, see
doc/REPORT.md). All §10 hard-stop conditions held (none triggered); the
full 1.5.2 → 1.6.1 A/B delta is in doc/REPORT.md §A/B. The baseline
`baseline-1.5.2` (commit `8b8ded4`) remains the revert target (§13).

**Owner decision (2026-10-16):** move the vendored libopus to **1.6.1**, taken from upstream
`https://gitlab.xiph.org/xiph/opus` (tag `v1.6.1`). This resolves review finding **B1** in
`doc/REVIEW.md` (spec v1.2 S1 stop condition not honoured; REPORT §1 claimed no newer stable
release exists).

This document is a plan, not an implementation record. Everything marked **[measured]** was
already measured by the reviewer in a throwaway spike (`/tmp/zopus-161`, repo copy + 1.6.1
tree, nothing in this repo touched). Do not re-derive those numbers; re-verify them on the
real tree.

---

## 0. Blocking input

None. The version choice is decided. Two sub-decisions are still open and must be answered by
the owner before §7 (§12 stop condition): **W1** (24-bit API) and **W2** (new application
values). Everything else can proceed without them.

## 1. Order of work and gate

0. **Pre-migration gate (§10A), must be green before M1:** P0 correct the false claim in
   `doc/REPORT.md` §1; P1 land the v1.2 review fixes on 1.5.2; P2 record
   `doc/BASELINE-1.5.2.md`; P3 `git init` + baseline commit so §13's rollback exists. Without P2
   every later measurement is a bare number instead of an A/B, and regressions cannot be
   attributed to the version change.

Then, in order:

1. **M1** Pin + vendor 1.6.1, verify provenance.
2. **M2** Source accounting delta (§4). Gate: `zig build` must fail before the edit and pass after.
3. **M3** Build-system and `config.h` deltas (§5).
4. **M4** Translate-c probe re-run against 1.6.1 headers (§6).
5. **M5** Wrapper decisions and changes (§7).
6. **M6** Test updates and new tests (§8).
7. **M7** Documentation rewrite of every version-dependent number (§9).
8. **M8** Bundled review fixes (§10) — same commit series, separate commits.

Do not start M5–M7 until M2–M4 are green.

## 2. Goal

Same product as spec v1.2: a static `libopus.a` (float, encode/decode only, no RTCD,
compile-time SIMD level selection) plus a thin Zig wrapper, built with Zig 0.17.0, consumable
from C. **The migration must not change the public shape of the Zig wrapper or the build
options** except where §7 says so.

Non-goals: enabling QEXT, OSCE/BWE, DRED, deep PLC, custom API, multistream, projection,
fixed-point, or RTCD. They stay compiled out.

---

## 3. M1 — Pin and provenance

- **M1.1 Upstream.** `https://gitlab.xiph.org/xiph/opus`, tag **`v1.6.1`**, commit
  `22244de5a79bd1d6d623c32e72bf1954b56235be` (2026-01-13). **[measured]**
- **M1.2 Artifact.** Vendor from the official release tarball
  `https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz` (the tarball, not a GitLab
  archive snapshot — the tarball is what upstream signs and what the release page checksums).
  - SHA-256 **[measured, matches the upstream release page]**:
    `6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1`
  - Record the hash in `README.md` and `doc/REPORT.md`. Never hand-write it: paste the output
    of `sha256sum`.
- **M1.3 Replace, don't patch.** `third_party/opus/` must be byte-identical to a fresh
  extraction of that tarball. Verify and record the command output:
  ```sh
  tar xzf opus-1.6.1.tar.gz && diff -r opus-1.6.1 third_party/opus   # must print nothing
  ```
- **M1.4 Version constant.** `build.zig:20` hardcodes `const LIBOPUS_VERSION = "1.5.2";`, which
  feeds `PACKAGE_VERSION` in the generated `config.h`. **[measured]** If it is not updated, the
  1.6.1 library reports `libopus 1.5.2` through `opus_get_version_string()` — the spike did
  exactly that, silently. **Required:** derive the value from `third_party/opus/package_version`
  (`PACKAGE_VERSION="1.6.1"`) at configure time, in the same place `checkSourceAccounting`
  already walks the tree, and fail the build if it cannot be parsed. A hardcoded constant is
  acceptable only with a build-time assertion that it equals the parsed value.
- **M1.5 Do not keep 1.5.2 around.** No `third_party/opus-1.5.2/`, no dual trees. Rollback is
  by reverting the commit series (§13).

---

## 4. M2 — Source accounting delta

**[measured]** Diffing a fresh 1.5.2 tree against a fresh 1.6.1 tree:

| | 1.5.2 | 1.6.1 |
|---|---|---|
| `.c`/`.s`/`.S` files | 255 | 262 |
| added | — | **7** |
| removed | — | **0** |
| content changed | — | 113 |
| `celt_sources.mk`, `silk_sources.mk`, `opus_sources.mk` | — | **no diff** → the upstream library file list is unchanged |
| group sizes in this project | core 132, sse2 3, sse4_1 6, avx2 3, neon 6, excluded 104 | **unchanged**, excluded 104 → 111 |

- **M2.1** Add exactly these 7 entries to `excluded` in `build/sources.zig`, each with a reason
  (the reviewer's spike used these reasons and they hold):

  | file | reason |
  |---|---|
  | `celt/mini_kfft.c` | standalone kiss-fft helper `#include`d by upstream tools/tests only (`celt/tests/test_unit_mini_kfft.c`, `src/qext_compare.c`, `dnn/dump_data.c`, `dnn/dred_compare.c`); in no upstream library list |
  | `celt/tests/test_unit_mini_kfft.c` | upstream unit test (S4) |
  | `dnn/bbwenet_data.c` | BBWENet weights; OSCE/BWE excluded (S4) |
  | `dnn/bwe_demo.c` | upstream tool; DRED/BWE excluded (S4) |
  | `dnn/dred_compare.c` | upstream tool; DRED excluded (S4) |
  | `src/qext_compare.c` | upstream tool; QEXT excluded (S4) |
  | `tests/test_opus_custom.c` | upstream test; custom API excluded (S4) |

- **M2.2** No file may move into `core`. **[measured]** Nothing new is required: the spike built
  and passed the whole suite with only the 7 `excluded` additions.
- **M2.3** The existing S3 guard does its job — the spike's first build failed with
  `source accounting error: file tests/test_opus_custom.c is in neither a build group nor the
  excluded list (S3)`. Keep the guard untouched; it is the migration's safety net.
- **M2.4** Header-only churn (no action, but note it in the report): added
  `celt/arm/mathops_arm.h`, `silk/mips/NSQ_mips.h`; removed `celt/mips/vq_mipsr1.h`,
  `silk/mips/NSQ_del_dec_mipsr1.h`, `silk/fixed/mips/noise_shape_analysis_FIX_mipsr1.h`.
  `opus_headers.mk` is unchanged → the same public headers are installed.

---

## 5. M3 — Build system and `config.h`

- **M3.1** `config.h` gains explicit `#undef` lines for the macros 1.6.1 introduces, so the
  configuration stays auditable. New in 1.6.1's `config.h.in` **[measured]**:
  `ENABLE_OSCE_BWE`, `ENABLE_QEXT`, `ENABLE_RES24`, `ENABLE_OPUS_CUSTOM_API`,
  `HAVE_ELF_AUX_INFO`. Leave all **undefined** and write them as `/* #undef X */`:
  - `ENABLE_QEXT` off ⇒ 96 kHz stays rejected (§7 W3, T10).
  - `ENABLE_OSCE`/`ENABLE_OSCE_BWE` off ⇒ the new BWE module is not compiled
    (`src/opus_decoder.c:444,452,595,1077`; CMake default `OPUS_OSCE=OFF`).
  - `ENABLE_RES24` off matches the **CMake** build (CMake never defines it); autotools defaults
    it **on**, but it only affects fixed-point internal resolution. Document the deviation.
  - `ENABLE_OPUS_CUSTOM_API` off keeps `opus_custom.h`'s contents out
    (`#if defined(CUSTOM_MODES) || defined(ENABLE_OPUS_CUSTOM_API)`).
  - `HAVE_ELF_AUX_INFO` off is correct for Linux/glibc (used only in `celt/arm/armcpu.c:194`).
- **M3.2** Everything else in the current `config.h` and in the group flags stays as is:
  `HAVE_CONFIG_H`, `OPUS_BUILD`, `VAR_ARRAYS`, `OPUS_WILL_BE_SLOW`, the `OPUS_X86_*` /
  `OPUS_ARM_*` macro sets, `-msse4.1`, `-mavx2 -mfma`. **[measured]** No SIMD source file was
  added or removed, and no new `OPUS_X86_*`/`OPUS_ARM_*` macro exists in 1.6.1.
- **M3.3** Object counts must be unchanged **[measured]**: baseline 135, v2 141, v3 144, v4 144,
  `-Dsimd=off` 132; aarch64 138 with 6 NEON objects; aarch64 `-Dsimd=off` 132. If any count
  moves, stop and explain (§12).
- **M3.4** CMake reference defaults for 1.6.1 **[measured]**: `OPUS_FIXED_POINT=OFF`,
  `OPUS_CUSTOM_MODES=OFF`, `OPUS_DRED=OFF`, `OPUS_OSCE=OFF`, **`OPUS_HARDENING=ON`**
  (autotools: `--enable-hardening` default yes). This project defines neither. That was already
  a deviation under 1.5.2; 1.6.1 contains `Fix pseudostack when hardening is disabled`
  (2025-12-10), so the deviation is now load-bearing. **Decide explicitly** and record it:
  either define `ENABLE_HARDENING` (matches upstream defaults, small cost) or document why the
  project stays without it. Do not leave it implicit.

---

## 6. M4 — Translate-c probe

- **M4.1** Re-run the probe against the 1.6.1 headers for **both** `x86_64-linux-gnu` and
  `aarch64-linux-gnu`, with a cold cache, and rewrite `probe/RESULTS.md` with the new date and
  outputs. **[measured]** C1, C2 and C4 pass unchanged on both targets with translate-c 2.0.1.
- **M4.2 C3 wording must change.** 1.6.1 renamed the private type-check macros
  (`Fix use of reserved identifiers`): `__opus_check_int` → `opus_check_int`,
  `__opus_check_*_ptr` → `opus_check_*_ptr`. **[measured]** The emitted module now reads
  ```zig
  pub inline fn OPUS_SET_BITRATE(x: anytype) @TypeOf(opus_check_int(x)) { … }
  ```
  (1.5.2 emitted `@TypeOf(__opus_check_int(x))`). The D5 workaround in `src/opus.zig` and
  `c/main.c` (use `OPUS_SET_BITRATE_REQUEST` + `opus_encoder_ctl`) is **still required and
  still correct** — the macro still expands to a typed expression rather than a CTL argument
  pair usable as a Zig call.
- **M4.3** Re-check the candidate list: translate-c **2.0.2** exists (2026-10-15). Probe it
  newest-first per spec v1.2 §1A and record the result; staying on 2.0.1 must be a recorded
  decision, not an unexamined default.
  **[measured by reviewer, 2026-10-16 — do not re-derive, re-verify]** 2.0.2 is commit
  `c11030012dc325d446474d17b78c242fd1d622ec`, package hash
  `translate_c-2.0.2-Q_BUWvBNBwBgPKQJPblip6M7AHNK_IPNPmyv4rSIQMQc`. Against the **1.6.1** headers
  it passes C1/C2/C4 on x86_64 and aarch64, C3 emits `opus_check_int` (0 `__opus_check` remnants,
  105 `opus_check_` references), C5 shows no translator warnings. End to end (1.6.1 tree +
  2.0.2): host suite, all five cross-check variants and aarch64 (138 objects, 6 NEON) pass, with
  T8 SNR 20.60/20.60/20.61/20.61/20.60 — identical to 2.0.1, i.e. the translate-c version does not
  affect codegen. **Decision: adopt 2.0.2** (spec §1A: newest-first, stop on first pass); keep
  2.0.1 documented as the fallback.
- **M4.4** Automate C3 and C5 in `probe/build.zig` (grep the emitted module for the macro shape;
  fail on translate-c warnings) so the audit trail is reproducible rather than "inspected by
  hand".

---

## 7. M5 — Public surface and the Zig wrapper

**[measured] Public header deltas 1.5.2 → 1.6.1** (`include/opus.h`, `opus_defines.h`,
`opus_multistream.h`, `opus_projection.h`, `opus_custom.h`; `opus_types.h` unchanged):

- New core entry points, 24-bit PCM: `opus_encode24`, `opus_decode24`
  (also `opus_decoder_dred_decode24`, and multistream/projection/custom variants that are out
  of scope).
- New encoder CTLs: `OPUS_SET/GET_OSCE_BWE` (4054/4055), `OPUS_SET/GET_QEXT` (4056/4057),
  `OPUS_SET/GET_IGNORE_EXTENSIONS` (4058/4059) — all in the *Encoder CTL* section.
- New application values: `OPUS_APPLICATION_RESTRICTED_SILK` (2052),
  `OPUS_APPLICATION_RESTRICTED_CELT` (2053), both accepted by `opus_encoder_init`
  (`src/opus_encoder.c:218-221`).
- **No new error codes** → `src/opus.zig`'s `Error` set is unchanged.
- `OPUS_GET_LOOKAHEAD` is still encoder-only (`src/opus_encoder.c:3082`; the top-level decoder
  CTL still returns `OPUS_UNIMPLEMENTED`) → deviation **D6 stands unchanged**.
- 96 kHz is accepted **only when `ENABLE_QEXT` is defined** (`src/opus_encoder.c:213-216`,
  `src/opus_decoder.c:141-145`). With QEXT off, 96000 → `OPUS_BAD_ARG`.

Decisions:

- **W1 (owner) — 24-bit API.** `opus_encode24`/`opus_decode24` are exported by the built
  archive regardless. Options: (a) out of scope, document that the library exports them and the
  wrapper does not expose them; (b) add `encode24`/`decode24` to the wrapper with `[]const i32`
  and the same validation rules. **Default if the owner is silent: (a).**
- **W2 (owner) — new applications.** Add `.restricted_silk` and `.restricted_celt` to
  `Application` in `src/opus.zig`, or document the omission. **Default if silent: add them**
  (they are plain `c_int` values, no new build config, and their absence is a gratuitous
  capability gap).
- **W3 — sample-rate validation stays.** `isSupportedSampleRate` keeps 8/12/16/24/48 kHz.
  Add a test asserting 96000 → `BadArg` (T10) and a comment naming `ENABLE_QEXT` as the gate,
  so a future QEXT enablement breaks loudly instead of silently.
- **W4 — no wrapper signature changes.** `encode`/`decode` keep `i16`.
- **W5 — exported-symbol audit.** **[measured]** Baseline archive exports go 371 → 386:
  - **new (16):** `opus_encode24`, `opus_decode24`, `opus_decoder_dred_decode24`,
    `opus_extension_iterator_{init,next,find,reset,set_frame_max}`,
    `opus_packet_extensions_{count,parse}_ext`, `celt_float2int16_c`, `downmix_int24`,
    `mapping_matrix_multiply_channel_{in,out}_int24`, `opus_limit2_checkwithin1_c`,
    `opus_pcm_soft_clip_impl`
  - **removed (1):** `skip_extension`
  - `opus_extension_iterator_*` and `opus_packet_extensions_*_ext` are declared only in
    `src/opus_private.h` → internal symbols leaking into the archive. Update the report's
    "exports beyond the core API" list; keep them (removing them would mean dropping TUs that
    `opus_encoder.c`/`opus_decoder.c` need).
  - Forbidden families must still be absent: `opus_multistream_{encoder,decoder}_create`,
    `opus_projection_*`, `opus_custom_{encoder,decoder}_create`, `ne10_*`, `dred_rdovae*`,
    `nnet_*`. **[measured]** All absent in 1.6.1. Note that `opus_custom_mode_create`,
    `opus_custom_encoder_ctl`, `opus_custom_decoder_ctl` remain present (they are in core TUs,
    not in a `custom.c` — the v1.2 report's D2 wording was wrong; fix it here).

---

## 8. M6 — Tests

- **M6.1** The existing suite passes on 1.6.1 with **no test edits** **[measured]**: host 9/9,
  cross-check 45/45 plus T1/T3/T7/T8. Thresholds do not need to change.
- **M6.2** Re-measure and re-record these (they move):
  | metric | 1.5.2 | 1.6.1 [measured] |
  |---|---|---|
  | T2 max int16 diff (threshold 8000) | 3075 | **3075** (unchanged) |
  | T2 SNR (min 15 dB) | 20.87 dB | **20.60 dB** |
  | T7 max diff baseline/v2/v3/v4/reference (threshold 8) | 1/1/1/1/0 | **1/1/1/1/0** |
  | T8 SNR baseline/v2/v3/v4/reference | 20.87/20.87/20.88/20.88/20.86 | **20.60/20.60/20.61/20.61/20.60** |
  | T8 max SNR delta (threshold 1.00) | 0.02 dB | **0.01 dB** |
  | C example `ENC_HASH` | `91cd580bbcb73068` | **`3a30938d9da32aec`** |
  | C example `DEC_HASH` | `a6a83aba6d2e4378` | **`532ffee0a473b88f`** |
  | `LOOKAHEAD` / `DECODED_SAMPLES` | 312 / 48000 | **312 / 48000** |
- **M6.3 T9 — cross-version interop (new).** Opus decoders are spec-compliant across versions,
  but PCM is **not bit-stable** across libopus versions. **[measured]** With the project's
  canonical signal (440 Hz, amplitude 10000, stereo, 48 kHz, 20 ms, 32 kbps,
  `OPUS_APPLICATION_AUDIO`): packets differ between 1.5.2 and 1.6.1, and all four
  encode/decode combinations (152→152, 152→161, 161→161, 161→152) produce four *different*
  decoded-PCM hashes. With a VOIP-application sweep, both encoder and decoder output were
  bit-identical. So: never store golden packets or golden PCM from a different libopus version.
  Add a test that encodes the canonical signal, writes the packets, and decodes them back with
  the *same* pinned library, asserting the recorded hashes; and record in the README that the
  hashes are version-pinned. (The reviewer's C probe at `/tmp/interop/interop.c` is a working
  starting point for a two-archive version of this if the owner wants true cross-version
  coverage; it needs a separate step because one binary cannot link two libopus versions.)
- **M6.4 T10 — 96 kHz rejected while QEXT is off** (`Encoder.init(96_000, 2)` → `BadArg`,
  same for `Decoder.init`).
- **M6.5 T11 — new CTLs are compiled out**: `OPUS_SET_QEXT_REQUEST`,
  `OPUS_SET_OSCE_BWE_REQUEST` return `Unimplemented` (documents that QEXT/OSCE are off).
- **M6.5b** Pin the 1-byte `out` behaviour of `Encoder.encode` (see P2.2): a valid frame size
  with a 1-byte `out` returns a 1-byte packet, because the wrapper does not bound `out.len`.
- **M6.6 T4 gaps from the review** (do them here, they are cheap): `pcm.len % channels != 0` →
  `BadArg`; corrupt packet → `InvalidPacket`; empty packet → PLC returns the full frame.
  **[measured]** all four already behave correctly; they are simply untested.
- **M6.7 T2 tightening from the review**: check both channels (currently channel 0 only) and
  tighten `T2_MAX_DIFF` from 8000 to ~4000 (measured 3075 on both versions). Record why.
- **M6.8** Remove the `std.debug.print` diagnostics from test steps (review finding C1: in Zig
  0.17 any test step that writes to stderr and actually runs prints a bogus
  `failed command: … --listen=-` block while the build still exits 0). Move the numbers into
  the README, or add a real `zig build test` step that runs them where a human asked for them.

---

## 9. M7 — Documentation

Every version-dependent string in `README.md` and `doc/REPORT.md` must be re-derived, not
edited from memory:

1. Title/first line, `build.zig` header comment, and `LIBOPUS_VERSION` → 1.6.1.
2. Tarball URL + SHA-256 (§3), tag + commit id, and the `diff -r` verification statement.
3. REPORT §1's false claim ("no newer stable release exists") must be replaced with the facts:
   1.6 (2025-12-15, `a8b13e40d751c7b40833b94fc9437c5c3439da89`) and 1.6.1 (2026-01-15,
   `22244de5a79bd1d6d623c32e72bf1954b56235be`) exist; v1.2's S1 stop condition was not honoured;
   the owner directed the move to 1.6.1.
4. REPORT date (v1.2's report is dated 2026-07-10, three months before its own spec).
5. Source accounting table: 254 → 261 `.c`/`.s` (262 including the `.S` duplicate), excluded
   104 → 111, group sizes unchanged.
6. All measured numbers from M6.2, plus object counts (unchanged) and the aarch64 evidence
   automated (§10.4).
7. Deviations: D2 wording fix (no `src/custom.c` in 1.6.1 either; the create functions are
   `#ifdef`-guarded in `celt/celt_encoder.c`/`celt/celt_decoder.c`), D6 unchanged, D7 rewritten
   with the correct mechanism, new deviations added: `ENABLE_HARDENING`/`ENABLE_RES24`
   (M3.4), `opus_check_*` rename (M4.2), extra exported symbols (W5).
8. Add a short "what 1.6.1 changes for us" note: 24-bit API present but unwrapped, QEXT/OSCE/
   96 kHz compiled out, new CTLs unimplemented, PCM not bit-stable across libopus versions.

---

## 10. M8 — Bundled review fixes (same branch, separate commits)

These are the v1.2 review's must/should fixes; doing them during the migration avoids a second
audit of the same diff.

1. **`sanitize_c = false`** on the C module (review B2). **[measured]** The default Debug
   `zig-out/lib/libopus.a` cannot be linked by an external C consumer
   (`undefined symbol: __ubsan_handle_type_mismatch_v1` and 14 more); ReleaseFast/ReleaseSafe
   link and run. Add a step that compiles and links an external-style consumer against
   `zig-out/include` + `zig-out/lib/libopus.a` so it cannot regress.
2. **`.paths` gains `"third_party"`** in `build.zig.zon` (review C2) — a fetched copy of this
   package currently cannot build at all. `.fingerprint` does not need to change.
3. **`c/main.c` includes `<opus/opus.h>`** against the installed include tree, and the two
   comments that already claim this are made true (review C6).
4. **Automate the aarch64 evidence** (review C5): compile the wrapper/`opus_c` module for
   aarch64 (currently nothing depends on it for non-host targets, so the Zig side is never
   type-checked there), and add an `aarch64-check` step that runs `readelf -h` and counts NEON
   objects instead of doing it by hand.
5. **Add a `zig build test` step** (the `build.zig` header comment already advertises one that
   does not exist).

---

## 10A. Sequencing: the pre-migration gate

The v1.2 review fixes land **before** M1, as a separate commit series, so the migration is
measured against a known-good baseline. Status as of 2026-10-16 (checked in the working tree):
**none of the three prerequisites is in place yet.**

| # | Prerequisite | Verification (must all pass) | Status 2026-10-16 |
|---|---|---|---|
| **P0** | REPORT §1 no longer asserts a false verification result | `grep -n "no newer stable" doc/REPORT.md` → no match; §1 names 1.6 / 1.6.1, the missed S1 stop condition, and the owner directive; report date not earlier than spec v1.2's date | ✅ **closed 2026-10-16** — §1 carries an explicit revision note naming 1.6/1.6.1, decision D-A and the baseline doc (the phrase now appears only inside that correction) |
| **P1** | Review fix pass on 1.5.2 (B2, C1, C2, C3, C4, hardening decision) | see checks below | ✅ **verified by reviewer 2026-10-16** (evidence below); hardening decided as **D9** (define `ENABLE_HARDENING` at the re-pin, deliberately not applied to the frozen baseline) |
| **P2** | Baseline recorded on 1.5.2 after the fix pass | `doc/BASELINE-1.5.2.md` exists, produced by P2.2's commands, cold cache, offline | ✅ **closed** — 114 lines, all P2.1 rows; reviewer re-ran cross-check in a fresh clone and every printed hash matches the table exactly |
| **P3** | VCS exists, so §13's rollback is real | `git log --oneline` shows a commit holding the P1 state | ✅ **closed** — `8b8ded4`, tag `baseline-1.5.2`, clean tree, 728 tracked files (228 under `zig-pkg/`); **fresh clone + fresh global cache + `unshare -rn` builds green in 1 m 17 s**, so the tracked `zig-pkg/` really is the offline source |

### Gate closed — two doc defects to fix as M6 step 0

**Migration accepted 2026-10-16.** All ten acceptance criteria verified from a fresh clone of tag
`1.6.1` (9 commits above `baseline-1.5.2`): cold offline build 1 m 16 s, 17/17 host tests, 36/36
steps, object counts unchanged, exports 371 → 388 (+18/−1), external consumer via **gcc** reports
`libopus 1.6.1`, aarch64-check 5/5, probe green on 1.6.1 headers with 2.0.2 adopted, S3 guard
proven to bite. Two residual nits, docs-only: the leak note undercounts (`opus_private.h`-only
exports are 9 of 18, not 7; internal-only overall is 15 of 18 — only the 24-bit trio is public),
and the tags are lightweight, so `git describe` fails (make `baseline-1.5.2` and `1.6.1`
annotated).

1. `doc/BASELINE-1.5.2.md`'s checklist says "translate-c probe re-run **only if the pin changes**".
   Wrong: the probe must be re-run against the **1.6.1 headers** regardless (M4.1/M4.2) — 1.6.1
   renamed `__opus_check_*` → `opus_check_*`, which is exactly the C3 surface, and C2 translates
   `opus.h` itself. The checklist contradicts this plan; fix the line.
2. Milestone label collision: REPORT and the baseline doc call the re-pin "milestone M6", but §8 of
   this plan is "M6 — Tests" and the migration as a whole is M1–M8. Use "the 1.6.1 re-pin
   (plan-1.6.1.md M1–M8)" or state the mapping explicitly.
3. The baseline checklist is a subset of §11's acceptance criteria (it omits the 7 new excluded
   sources, deriving `PACKAGE_VERSION` from `package_version`, the new-macro `#undef` audit, the
   object-count invariance check, W1/W2, T9/T10/T11 + M6.5b, and the M7 doc rewrite). Point it at
   §11 rather than implying it is complete.

### P1 verification results (reviewer, 2026-10-16, independent)

Run in clean copies (`/tmp/zopus-verify`, `/tmp/zv-fresh`), never in the working tree:

| Item | Reviewer evidence | Verdict |
|---|---|---|
| B2 | `nm --undefined-only zig-out/lib/libopus.a \| grep -c ubsan` → **0**; **system gcc 14.2 (glibc, no Zig)** compiles and runs a public-API consumer against the **Debug** archive; `ldd` → only `libc`, `libm` | ✅ stronger than the worker's `zig cc` check |
| C1 | no `failed command` block in any build; `zig build test` exists and is a clean no-op for `-Dtarget=aarch64-linux-gnu` | ✅ |
| C2 | `zig fetch <repo>` → package contains `third_party/` (475 entries, 253 `.c`); **the fetched copy builds and passes the consumer check** | ✅ |
| C3 | loop is genuinely per-channel (`pcm_in[i*CHANNELS+ch]` vs `decoded[(la+i)*CHANNELS+ch]`, max over both); `T2_MAX_DIFF = 4000`; reviewer measured 3075 on both channels → 1.30× margin | ✅ |
| C4 | the three new tests really assert `BadArg` / `InvalidPacket` / PLC `= 960`; host suite **12/12** | ✅ |
| C5 | `zig build aarch64-check -Dtarget=aarch64-linux-gnu` → 5/5 (AArch64 machine type, 6 NEON objects, required/forbidden symbols, static linkage); `wrapper_compile_check` compiles the wrapper for aarch64 | ✅ |
| C6 | `c/main.c` uses `<opus/opus.h>`; `gcc -I zig-out/include` resolves it | ✅ |
| C7/C8 | REPORT date 2026-10-16 + revision note; D2 no longer cites `src/custom.c`; D4/D7 marked revised | ✅ |
| Object counts | 135 / 141 / 144 / 144 / 132; aarch64 138 (6 NEON); aarch64 `-Dsimd=off` 132 — **unchanged** | ✅ |
| cross-check | all checks pass, incl. new **T3-ext** per variant; T7 `1/1/1/1/0`; T8 Δ ≤ 0.02 dB; 5 test binaries × 12 | ✅ |
| Provenance | `diff -r /tmp/opus-1.5.2 third_party/opus` → identical; no `@cImport` anywhere | ✅ |
| Cold + offline | fresh local **and** global cache (`ZIG_GLOBAL_CACHE_DIR`), `unshare -rn` → **1 m 17 s, exit 0** | ✅ |
| C example | `ENC_HASH=91cd580bbcb73068`, `DEC_HASH=a6a83aba6d2e4378`, `LOOKAHEAD=312`, `DECODED_SAMPLES=48000` — unchanged by `sanitize_c = .off` | ✅ |

Reviewer nits (non-blocking):

1. `addExternalConsumerCheck` hardcodes `.zig-cache/external_consumer`. Verified working even with
   `--cache-dir <other>` (Zig still creates `.zig-cache`), but `b.cache_root` is the correct
   handle and would not depend on that behaviour.
2. The consumer check uses `zig cc`. A system-compiler variant (gcc/clang when present) is
   strictly stronger — the reviewer proved gcc works, so the finding is closed either way; just
   don't let the step's name imply it exercises a foreign toolchain.
3. `sanitize_c = .off` removes UBSan instrumentation from the vendored C code entirely. 1.6.1's
   changelog is full of UBSan-discovered fixes, so keep the capability: an opt-in `-Dubsan` that
   builds a **separate, non-installed** archive for CI keeps the shipped artifact clean without
   losing the diagnostics. Decide during M3 — it interacts with `ENABLE_HARDENING`.
4. T2's measured values now print only on failure, and cross-check prints no T2 at all. Acceptable
   (README line 77, REPORT §7 record them) — which is exactly why P2's baseline file matters.

### P1 checks (mechanical)

```sh
# B2 — external C consumer links the DEFAULT (Debug) archive
grep -n "sanitize_c" build.zig                       # expect: sanitize_c = false on the C module
zig build                                            # default Debug build
zig cc -O2 -I zig-out/include consumer.c zig-out/lib/libopus.a -lm -o consumer && ./consumer
nm --undefined-only zig-out/lib/libopus.a | grep -c ubsan    # expect 0
# plus a build step that runs the above, so it cannot regress

# C2 — the package is self-contained
grep -n '"third_party"' build.zig.zon                # expect: present in .paths

# C1 — no misleading stderr from test steps
grep -n "debug.print" tests/test.zig tests/cross_runner.zig   # expect: none in test paths
zig build 2>&1 | grep -c "failed command"           # expect 0

# C3 — T2 tightened and covers both channels
grep -n "T2_MAX_DIFF" tests/test.zig                # expect ~4000, with a comment justifying it
grep -n "for (0..signal.CHANNELS)" tests/test.zig   # expect: per-channel loop

# C4 — T4 gaps closed
grep -n "InvalidPacket\|channels != 0\|empty packet\|PLC" tests/test.zig

# hardening — explicit decision, not an omission
grep -n "ENABLE_HARDENING" build.zig                # defined, or a comment recording the decision
```

### P2.1 Baseline file

`doc/BASELINE-1.5.2.md`, one table, produced on 1.5.2 **after** P1, cold cache, offline:

| row | why it matters for the migration |
|---|---|
| object counts: baseline / v2 / v3 / v4 / `-Dsimd=off` / aarch64 / aarch64 `-Dsimd=off` | M3.3 expects these unchanged |
| T2 per-channel `max_diff` and SNR, plus combined, and `n_overlap` | M6.2 re-measures; both channels, not channel 0 |
| T7 diffs, T8 SNRs and max delta | M6.2 re-measures |
| C example `ENC_HASH`, `DEC_HASH`, `LOOKAHEAD`, `DECODED_SAMPLES` | M6.2 expects the hashes to change |
| exported symbol count (`nm --defined-only --extern-only \| wc -l`) | W5 expects 371 → 386 |
| `libopus.a` size, Debug **and** ReleaseFast | P1's `sanitize_c` change moves the Debug size; record it after P1 so the 1.6.1 delta (+3.4%) stays comparable |
| external-consumer `opus_get_version_string()` output | migration criterion 5 expects `libopus 1.6.1` |

### P2.2 Reviewer's independent 1.5.2 numbers (cross-check these)

Measured by the reviewer on 1.5.2, x86_64 host, Debug, canonical signal — a baseline that
disagrees with these needs an explanation:

```
T2 channel 0: max_diff=3075  snr=20.87 dB
T2 channel 1: max_diff=3075  snr=20.87 dB      # identical: the canonical tone is in-phase
T2 combined:  max_diff=3075  snr=20.87 dB   n_overlap=47688
```

So the both-channel extension does **not** move the number for the current signal, and
`T2_MAX_DIFF = 4000` is safe on 1.5.2 (measured 3075, 1.3x margin).

Also confirmed: `Encoder.encode` does **not** bound `out.len`. With a valid frame size and a
1-byte `out`, upstream's special case (`src/opus_encoder.c:1100`,
`max_data_bytes==1 && st->Fs == frame_size*10`) returns a 1-byte ToC-only packet rather than
`BufferTooSmall`. Upstream behaviour, not a wrapper bug — but unpinned.

### If a prerequisite is not met

- P0 not done → do not start M1. A false claim in the audit trail outlives every later commit.
  D-A is already answered by the owner (re-pin to 1.6.1), so this is a three-line text edit, not
  an open decision.
- P1 partially done → start M1 only for the parts P1 does not touch, and keep the un-done P1
  items in M8; do not let the version swap absorb behaviour changes (they become unattributable).
- P2 not done → M6.2's numbers are unattributable (no A/B). Produce the baseline before
  touching `third_party/`.

### Effect on §10 (M8) once P1 lands

M8.1 (`sanitize_c`), M8.2 (`.paths`), M8.3 (`<opus/opus.h>`) and the C1/C3/C4 parts of M6.6–M6.8
become **no-ops** — verify they are present, do not redo them. M8.4 (aarch64 automation) and
M8.5 (`zig build test`) stay in M8 unless P1 covered them. Re-check each against the table above
rather than assuming.

## 11. Acceptance criteria

1. `third_party/opus/` is byte-identical to `opus-1.6.1.tar.gz` (SHA-256
   `6ffcb593…11a1`), verified by `diff -r` with the command output recorded.
2. `zig build`, `zig build cross-check`, `zig build -Dtarget=aarch64-linux-gnu`,
   `zig build -Dcpu=x86_64_v{2,3,4}`, `zig build -Dsimd=off` all succeed from a clean checkout
   with a cold cache, offline.
3. Host suite and cross-check pass; the recorded numbers match M6.2's 1.6.1 column.
4. Object counts match M3.3 exactly.
5. `opus_get_version_string()` returns `libopus 1.6.1` from an external consumer compiled
   against the installed headers in the **default** (Debug) build.
6. Source accounting: **262** `.c`/`.s`/`.S` files (the walk was case-sensitive at plan time and
   missed `.S`; fixed in the close-out commit), each in exactly one group or the excluded list; the
   build fails if a file is unaccounted (demonstrated by temporarily deleting an entry — verified
   by the reviewer: removing `celt/arm/celt_pitch_xcorr_arm-gnu.S` fails with the S3 error).
7. Probe RESULTS.md regenerated for 1.6.1 headers on x86_64 and aarch64, with the
   `opus_check_*` rename recorded and translate-c 2.0.2 either adopted or explicitly declined.
8. New tests T9/T10/T11 and the T4/T2 improvements are present and passing.
9. README and REPORT contain no 1.5.2-era number or claim.
10. Every number in the migration report is an A/B against `doc/BASELINE-1.5.2.md`, and every
    change is attributed (version change vs. test change).

## 12. Stop and report

Stop and report to the owner rather than working around:

- Any of the §10A prerequisites unmet when M1 is scheduled to start (P0 especially).

- Any object-count or group-size change (M3.3) — it means the group model no longer matches
  upstream.
- Any compile error in `core` or a SIMD group, or a new required `config.h` macro.
- Any of the forbidden symbol families appearing in an archive.
- T2/T7/T8 failing at the current thresholds, or a T2 SNR below 18 dB.
- A translate-c probe failure (C1–C5) against the 1.6.1 headers.
- Any decision to enable QEXT/OSCE/DRED/hardening — these change the shipped feature set.
- W1/W2 unanswered when M5 is reached: proceed with the stated defaults and flag it, do not
  invent a third option.

## 13. Rollback

**Requires P3 (VCS).** There is no `.git` in the working tree, so "revert the stack" is not
currently possible. Before M1: `git init`; add `.gitignore` for `.zig-cache/`, `zig-out/`,
`probe/.zig-cache/`, `probe/zig-out/` (keep `zig-pkg/` tracked); commit the P1 state as the
baseline commit.

The migration is then one revertable stack: (1) vendor swap + accounting, (2) build/config,
(3) probe, (4) wrapper, (5) tests, (6) docs, (7) bundled review fixes. Reverting the stack
restores 1.5.2 exactly, because `third_party/opus/` is replaced wholesale and never patched.
Record the exact revert command in the report.

---

## Appendix A — Reviewer spike evidence

Reproduce with:

```sh
# provenance
curl -sL https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz | sha256sum
# 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
curl -s "https://gitlab.xiph.org/api/v4/projects/xiph%2Fopus/repository/tags?per_page=8"
# v1.6.1 2026-01-13 22244de5a79bd1d6d623c32e72bf1954b56235be
# v1.6    2025-12-15 a8b13e40d751c7b40833b94fc9437c5c3439da89
curl -s "https://gitlab.xiph.org/api/v4/projects/xiph%2Fopus/repository/compare?from=v1.5.2&to=v1.6.1" | jq '.commits|length'   # 399

# tree delta
find opus-1.6.1 \( -name '*.c' -o -name '*.s' -o -name '*.S' \) | sort > a
diff -rq opus-1.5.2 opus-1.6.1            # 7 added, 0 removed, 113 changed .c/.s/.S
diff -u opus-1.5.2/celt_sources.mk opus-1.6.1/celt_sources.mk   # and silk_/opus_: no diff

# spike: repo copy + 1.6.1 tree + 7 excluded entries, nothing else
cp -a /tmp/opus-1.6.1 <copy>/third_party/opus
zig build            # first run fails on tests/test_opus_custom.c (S3 guard), then passes 9/9
zig build cross-check   # 45/45 + T1/T3/T7/T8, numbers in M6.2
zig build -Dtarget=aarch64-linux-gnu   # 138 objects, 6 NEON, AArch64 C example
(cd probe && zig build && zig build -Dtarget=aarch64-linux-gnu)   # C1/C2/C4 pass
nm --defined-only --extern-only zig-out/lib/libopus.a | wc -l     # 371 -> 386

# version-string trap (build.zig:20)
zig cc -O2 -I <copy>/zig-out/include ver.c <copy>/zig-out/lib/libopus.a -lm && ./ver
# prints "libopus 1.5.2" until LIBOPUS_VERSION is fixed

# cross-version interop (see M6.3)
zig cc -O2 -I opus-1.5.2/include interop.c zopus-152/zig-out/lib/libopus.a -lm -o i152
zig cc -O2 -I opus-1.6.1/include interop.c zopus-161/zig-out/lib/libopus.a -lm -o i161
./i152 enc sig.bin pkt152 audio && ./i161 enc sig.bin pkt161 audio   # packets DIFFER
./i152 dec … pkt152 ; ./i161 dec … pkt152 ; ./i161 dec … pkt161 ; ./i152 dec … pkt161  # 4 distinct dec hashes

# performance (5000 x 20 ms frames, ReleaseFast archives)
# encode: 1.5.2 273.4x / 270.6x realtime   1.6.1 271.9x / 269.1x realtime   (noise)
# decode: 1.5.2 1107.6x / 1101.2x          1.6.1 1110.0x / 1101.4x          (noise)
# archive size: 2,339,454 -> 2,418,358 bytes (+3.4%)
```

**Notable upstream changes in scope** (from the 399-commit compare, v1.5.2..v1.6.1):
UB/overflow fixes (`Fix undefined left shift of negative value`, `Fix multiple unsequenced
modifications`, `Avoid integer overflows on very large bitrates`, `Fix integer overflow in
compute_stereo_width()`, `Fix int overflow in tone_detect() for stereo`, `UBSan fixes`),
decoder-input hardening (`Fix overflow and OOB read for large ext lengths`, `Fix LBRR detection
for ToC-only single-byte packet`, `Abort if we overflow the pseudostack`,
`Fix pseudostack when hardening is disabled`), and x86 kernel fixes
(`Fix run-time warning in NSQ_del_dec_avx2()`, `fixing vec_avx.h when compiled without __AVX__`,
`Fix AVX detection code`). Out of scope but shipped: 24-bit API, QEXT/96 kHz, OSCE/BBWENet,
OpusCustom cleanup.

Post-acceptance (2026-10-16): the two residual nits above were fixed in a
follow-up commit (leak note now gives the full 15/18 internal-only
breakdown; both tags re-created as annotated so `git describe` works), and
tag `1.6.1` was re-pointed to that commit — 10 commits above
`baseline-1.5.2`. No code, build, or measured-number changes.
