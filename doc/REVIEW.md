# Review of the zopus implementation (spec v1.2)

**Reviewer:** independent review of `README.md` + `doc/REPORT.md` against `doc/plan.md`
**Date:** 2026-10-15 · **Toolchain used for review:** Zig 0.17.0 (`/home/ldiaz/.local/zig/zig`), host x86_64-linux-gnu
**Method:** every load-bearing claim in the README/REPORT was re-derived from scratch (fresh
downloads, cold build caches, clean checkouts, `nm`/`readelf`/`objdump`, a network-isolated
build, an external C consumer, and extra adversarial tests added to a throwaway copy).
Nothing in the repo was modified.

## Verdict

**Technically the implementation is correct and the reported measurements are honest and
reproducible.** I could not find a single functional defect in the build, the SIMD level
selection, the source accounting, the wrapper, or the test results — the numbers in the
README/REPORT match what I measured byte-for-byte.

**The review is nevertheless NOT a pass as-is.** Two items are blocking, and they are both
about *process and claims*, not code:

1. Spec **S1 / §12 stop condition was not honoured**, and REPORT §1 asserts a verification
   result that is **false** (a newer stable libopus exists and has for ~9 months).
2. The default `zig build` artifact — the thing this project exists to deliver — **cannot be
   linked by an external C project** (UBSan references). Spec B5/§9 is only satisfied for the
   in-repo example.

Everything else is fixable in a short follow-up. Detailed findings below, each with the
evidence I generated.

---

## A. Verified correct (independently reproduced)

| Claim | How I verified it | Result |
|---|---|---|
| Tarball SHA-256 `65c1d2f7…7ce1` | downloaded `opus-1.5.2.tar.gz` from downloads.xiph.org, `sha256sum` | **exact match** |
| `third_party/opus/` byte-identical to 1.5.2, unmodified | fresh extraction + `diff -r opus-1.5.2 third_party/opus` | **zero differences** (AC-4 ✅) |
| S3 source accounting complete | enumerated all `.c`/`.s` in the tree (254) and diffed against the lists in `build/sources.zig` | 254 listed, 254 in tree, **no duplicates, no gaps** (AC-6 ✅). Group sizes 132/3/6/3/6 + 104 excluded match REPORT §8 exactly |
| `checkSourceAccounting` actually enforces it | read the walker + `assertAllExist`; it also rejects grouped∩excluded and phantom entries | sound |
| Clean-checkout build works, offline | copied repo without `.zig-cache`/`zig-out`, `ZIG_GLOBAL_CACHE_DIR` fresh, and separately `unshare -rn zig build` | **exit 0, no network needed** (B7 ✅; deps are vendored in `zig-pkg/`) |
| Host suite 9/9 | ran the produced test binary directly | `All 14 tests passed` (9 repo + 5 of mine); repo suite: 9/9 |
| cross-check 45/45 + T1/T3/T7/T8 | cold-cache `zig build cross-check` | `66/66 steps succeeded; 45/45 tests passed`; T3/T7/T8/T1 all OK |
| T2: lookahead 312, max diff 3075, SNR 20.87 dB | test output | **identical** |
| T7: 1/1/1/1/0, threshold 8 | cross_runner output | **identical** |
| T8: 20.87/20.87/20.88/20.88/20.86, Δ≤0.02, threshold 1.00 | cross_runner output | **identical** |
| `ENC_HASH=91cd580bbcb73068`, `DEC_HASH=a6a83aba6d2e4378`, `LOOKAHEAD=312`, `DECODED_SAMPLES=48000` | ran `zig-out/bin/opus_c_example` | **identical** |
| Object counts 135/141/144/144/132 (x86), 138 (aarch64 NEON), 132 (aarch64 `-Dsimd=off`) | `ar t` on each archive | **identical** |
| X1/X4 level selection incl. v4→avx2 | T1 unit test + `-Dcpu=x86_64_v{2,3,4}` builds (141/144/144 objects) | ✅ |
| B6/D3: default CPU forced to baseline | bare `zig build` on an AVX-512 host → 135 objects, **0** SSE4.1/AVX2 objects | ✅ |
| B10: `-Dsimd=off` → no SIMD group, no SIMD macros | generated `config.h` shows all `OPUS_X86_*`/`OPUS_ARM_*` as `#undef`; 132 objects | ✅ |
| X2: PRESUME/MAY_HAVE macros | inspected generated `config.h` for each level | correct per level |
| SIMD paths are actually *live* (not dead code) | `nm --undefined-only` per archive: baseline → `celt_inner_prod_sse`, `xcorr_kernel_sse`, `dual_inner_prod_sse`, `comb_filter_const_sse`, `op_pvq_search_sse2`; v2 → +`silk_NSQ_sse4_1`, `silk_NSQ_del_dec_sse4_1`, `silk_VAD_GetSA_Q8_sse4_1`, `silk_VQ_WMat_EC_sse4_1`; v3/v4 → +`celt_pitch_xcorr_avx2`, `silk_NSQ_del_dec_avx2`, `silk_inner_product_FLP_avx2` | ✅ dispatch works with RTCD off |
| `sources.zig` comment that `pitch_sse2.c`, `celt_lpc_sse4_1.c`, `pitch_sse4_1.c` compile to nothing in the float build | `nm --defined-only` on those objects | **0 exported symbols each** — comment is accurate |
| X4 note (v4 may still need AVX-512) | `objdump -d` every object in `libopus_v4.a` for `%zmm`/`%k0-7` | none emitted in the Debug build; note is conservative, not wrong |
| No `@cImport` in project code | `grep -rn "@cImport" src build.zig build tests c probe` | only hit is inside the vendored translate-c README (AC-5 ✅) |
| Probe G1/G2 reproducible | `cd probe && zig build` and `-Dtarget=aarch64-linux-gnu`, both with cold caches | C1, C2 compile; C4 `cmp` of two translations passes; both targets ✅ |
| C3 claim about the translated macro | grepped the generated `opus_c.zig` | `pub inline fn OPUS_SET_BITRATE(x: anytype) @TypeOf(__opus_check_int(x))` — exactly as reported; D5 workaround (`OPUS_SET_BITRATE_REQUEST` = 4002 + `opus_encoder_ctl`) is correct and used in both wrapper and C example |
| D6 (`OPUS_GET_LOOKAHEAD` is an encoder CTL here) | `grep OPUS_GET_LOOKAHEAD src/*.c` → only `opus_encoder.c:2835` and `opus_multistream_encoder.c:1174`; `opus_defines.h:154` sits in the *Encoder CTL* section | **correct**; decoder CTL genuinely returns `OPUS_UNIMPLEMENTED` |
| D2 substance | `opus_encoder.c` calls `opus_packet_pad` (:1261, :2450), `opus_repacketizer_init/cat/out_range_impl` (:1606–1673) → `repacketizer.c` is a hard link dep; `opus_dred_alloc`/`opus_dred_get_size` are `#ifdef ENABLE_DRED`-guarded stubs in `opus_decoder.c` (:1362–1375) | **correct**; `nm` on all five archives confirms `opus_multistream_encoder*`, `opus_multistream_decoder*`, `opus_projection_*`, `opus_custom_{encoder,decoder}_create`, `ne10_*`, `dred_rdovae*`, `nnet_*` are all absent |
| Wrapper contract (validate before C, no panics) | added 5 adversarial tests to a scratch copy: garbage packet → `InvalidPacket`; empty packet → PLC returns 960 frames; `pcm.len % 2 != 0` → `BadArg`; undersized decode buffer → `BufferTooSmall`; tiny `out` → upstream 1-byte special case, no panic | ✅ no panics, correct errors |
| aarch64 compile+link (T1/T3, AC-3) | `zig build -Dtarget=aarch64-linux-gnu` (and `-Dsimd=off`); `readelf -h` on `celt_neon_intr.o` and on `opus_c_example` | ELF64 **AArch64**; 6 NEON objects present; C example links; nothing executed ✅ |
| C example uses only the public API (AC-7) | read `c/main.c` | ✅ |

---

## B. Blocking findings

### B1. S1 was not honoured, and REPORT §1 states a false result — **must fix**

REPORT §1: *"Version: 1.5.2 (pinned per S1; downloads.xiph.org/releases/opus/ checked first —
no newer stable release exists)."*

That is not true, and it is not a judgement call:

```
$ curl -sL https://downloads.xiph.org/releases/opus/ | grep -oE 'opus-1\.[0-9.]+\.tar\.gz'
… opus-1.5.2.tar.gz  opus-1.6.tar.gz  opus-1.6.1.tar.gz
  opus-1.6.tar.gz   listed 2025-12-15
  opus-1.6.1.tar.gz listed 2026-01-15
```
`opus-codec.org/release/stable/2026-01-14/libopus-1_6_1.html` — it is published under
**/release/stable/**, i.e. a stable release, ~9 months before the probe date (2026-10-14).

Spec S1: *"Before pinning, check downloads.xiph.org/releases/opus/ for a newer stable release.
If one exists, stop and report."* Spec §12 lists exactly this as a stop condition.

Two separate problems: (a) the stop condition was skipped; (b) the report asserts a check
result that fails when re-run. The second is the more serious one — the report is the audit
trail, and this line is not trustworthy.

**Required:** escalate to the owner. Either (i) re-do the work against 1.6.1, or (ii) get an
explicit owner waiver recording that 1.5.2 is pinned deliberately (the spec title does say
"libopus 1.5.2", so a waiver is plausible — but it must be the owner's decision, written down,
and REPORT §1 must be corrected to state the facts). Note 1.6 also changes the surface you
care about (it drops the private `__opus_check_*` macros that C3's macro translation depends
on), so this is not a no-op re-pin.

### B2. The default build's `libopus.a` is not linkable by an external C project — **must fix**

This project's stated purpose (README line 1–3) is a static libopus "linked statically for C".
The default `zig build` (Debug) compiles the C sources with C sanitisation on, so the
installed archive carries UBSan references:

```
$ zig build                       # default = Debug
$ zig cc -O2 -I zig-out/include consumer.c zig-out/lib/libopus.a -lm
ld.lld: error: undefined symbol: __ubsan_handle_type_mismatch_v1
>>> referenced by init_encoder.c:56 … (silk_init_encoder) in archive zig-out/lib/libopus.a
… 14 more undefined __ubsan_handle_* symbols
```
With `-Doptimize=ReleaseFast` or `-Doptimize=ReleaseSafe` the same consumer compiles, links and
runs (`consumer ok enc=3 dec=960 version=libopus 1.5.2`). The in-repo example links only
because the build system supplies the sanitizer runtime for artifacts it builds itself.

B5 says "C code includes `<opus/opus.h>`, links `libopus.a`"; T3 says "compiles with `zig cc`,
links the static library". Both hold only for the in-tree example and only in non-Debug modes.

**Required:** set `sanitize_c = false` on the C module (upstream C code is not written to be
UBSan-clean, and a shipped static library should not require the consumer to link Zig's
sanitizer runtime), or make the installed artifact explicitly opt-in/opt-out and document it in
the README build section. Add a test/step that compiles an external-style consumer against
`zig-out/include` + `zig-out/lib/libopus.a` so this cannot regress.

### B3. B-0 deviation (REPORT D1) — accept retroactively, but it needs owner sign-off

The spec is unambiguous: B-0 missing ⇒ stop (§12). The worker proceeded. Mitigating facts,
which I verified rather than took on trust:

- `git+https://codeberg.org/ziglang/translate-c` is real and is the official ZSF package — the
  Zig 0.17.0 release notes name it ("`std.Build.Step.TranslateC` is deprecated in favor of an
  explicit package dependency on official ZSF translate-c package").
- Tag `2.0.1` → commit `4f5ad374e50d1a98d3da79fa5d3bda9949103bf7` (Codeberg API) — matches the
  pin in both `build.zig.zon` files. So the hash was not invented.

So the outcome is defensible, but the *process* was not, and the report itself flags it as
"Flagged for owner confirmation". Keep it flagged; get the answer in writing.

Related, and actionable now: **translate-c 2.0.2 exists** (tag 2.0.2, commit `c1103001…`,
2026-10-15 — the day after the probe ran). `probe/RESULTS.md`'s candidate list is stale.
Re-run the probe against 2.0.2 and record it, or record the decision to stay on 2.0.1.

---

## C. Substantive issues (should fix)

### C1. REPORT D7 is a misdiagnosis — the "failed test step" is deterministic and cosmetic

I reproduced it on a cold cache: `zig build cross-check` printed five blocks of the form

```
+- run test test_baseline w
T2: lookahead=312 max_diff=3075 …
failed command: ./.zig-cache/o/…/test_baseline … --listen=-
```
yet the final summary was `66/66 steps succeeded; 45/45 tests passed` and **exit code 0**.

Minimal repro (2-line project, one *passing* test that calls `std.debug.print`):

```
install
+- run test w
diagnostic line
failed command: ./.zig-cache/o/…/test … --listen=-
EXIT=0
```

Cause, from the Zig 0.17 sources: `Maker/Step/Run.zig` sets `result_failed_command`
unconditionally before spawning and only clears it in the `has_side_effects` path (see the
comment at `Run.zig:734`); `Maker.zig` prints the step's stderr "no matter the result", and
`printStepFailure`'s fallback branch emits the literal `" w"`. So: **any test step that writes
to stderr and actually runs (i.e. is not cached) prints this block, and the build still
succeeds.** It is not a race, not a "test-server failure", and re-running doesn't "fix" it —
the step is just cached the second time.

The worker's conclusion ("not a defect in this project's tests") is right; the explanation and
the "five consecutive runs all pass" framing are not. **Fix:** stop printing diagnostics from
tests (put the measured numbers in the README, or gate the print behind an option), and rewrite
D7 with the correct mechanism so the next person doesn't chase a phantom race.

### C2. `build.zig.zon` `.paths` omits `third_party/`

```zig
.paths = .{ "build.zig", "build.zig.zon", "build", "src", "c", "tests", "README.md", "doc" };
```
A fetched copy of this package has no `third_party/opus/`, so `checkSourceAccounting` fails with
"vendored tree not found" and no source can be compiled. Add `"third_party"` (excluding `probe`
is correct — the main build must not reference it, and it doesn't).

### C3. T2's tolerance is close to vacuous, and it only checks one channel

- `T2_MAX_DIFF = 8000` against a signal of **amplitude 10000**. A codec that returned near-silence
  would still pass. Measured value is 3075; the stale binary still in `.zig-cache`
  (`o/925e79dc…/test`) prints `threshold 1000` and **fails** — i.e. the threshold was raised 8×
  after a failure. The spec leaves T2's threshold open, but a jump that large needs justification
  in the report, and 8000 is not defensible on its face. Tighten to ~4000 (measured + ~30%).
- The comparison uses `pcm_in[i * CHANNELS]` vs `r.decoded[(la + i) * CHANNELS]` — **left channel
  only**. T8's `snrDb` correctly walks both channels; T2 should too. A channel-inversion or
  right-channel-only bug would pass T2 today.

### C4. T4 is thinner than the spec's intent, and the passing cases I probed are untested

T4 covers bad sample rate, bad channel count, bad frame size, and a too-small decode buffer. It
does not cover: `pcm.len % channels != 0`, a corrupt packet (`InvalidPacket`), or the empty-packet
PLC path the spec explicitly names ("An empty packet triggers packet loss concealment"). I added
these to a scratch copy and they all behave correctly — which is exactly why they should be
permanent tests rather than a reviewer's ad-hoc checks.

### C5. For non-host targets the Zig side is never compiled

In `build()`, `opus_c` (translate-c module) and `opus_mod` (the wrapper) are created for the
requested target, but for a non-host target nothing depends on them: no tests (correct per spec),
no C example import, no cross-check. The aarch64 build therefore only compiles the C library and
the C example (7 steps). G2 is still satisfied because the *probe* compiles `test_opus.zig` for
aarch64 — but the main build gives no signal that `src/opus.zig` type-checks against the
aarch64-translated header. Add an aarch64 compile-only artifact for the wrapper, and consider an
`aarch64-check` step that automates the `readelf -h` / NEON-object / link checks the REPORT
currently performs by hand (T1 asks for that evidence; it is currently manual and therefore
unrepeatable).

### C6. Include-path documentation contradicts the code

- `c/main.c`'s own header comment: *"includes `<opus/opus.h>`"*; the code: `#include <opus.h>`.
- `build.zig`'s `buildCExample` comment: *"includes `<opus/opus.h>`, resolved against the
  library's emitted include tree"*; the code adds `third_party/opus/include` as the include dir.

D4 admits the deviation, but the comments still assert the opposite of what the code does, and
spec §9/B5 says C code includes `<opus/opus.h>`. I confirmed the installed layout *does* support
the canonical form (`zig cc -I zig-out/include` + `#include <opus/opus.h>` works in
ReleaseFast/ReleaseSafe). Make the example use `<opus/opus.h>` against the emitted include tree —
it is one include-path change and it removes the discrepancy between the deliverable's contract,
its documentation, and its own example.

### C7. REPORT §13 date is wrong

REPORT is dated **2026-07-10**; the plan is dated 2026-10-14 and every file in the tree is
mtime 2026-10-14/15. A report that predates its own spec by three months undermines the audit
trail — fix the date (see also B1: the one other date-like factual claim in §1 is also wrong).

### C8. D2's `src/custom.c` attribution is wrong (repeated in `tests/cross_runner.zig`)

`src/custom.c` does not exist in 1.5.2. The real situation, which I checked:
`opus_custom_encoder_create`/`opus_custom_decoder_create` are `#ifdef CUSTOM_MODES`-guarded in
`celt/celt_encoder.c:148` / `celt/celt_decoder.c:179` (hence correctly absent), while
`opus_custom_mode_create`, `opus_custom_encoder_ctl`, `opus_custom_decoder_ctl` **are** exported
from the core TUs. The forbidden-symbol check passes as claimed, but D2's prose is
self-contradictory (it says these are "defined unconditionally" and then lists the create
functions as forbidden) and cites a non-existent file in two places. Also worth stating
explicitly in the README that `opus_custom_mode_create`/`*_ctl` remain present.

---

## D. Minor / nits

1. `build.zig`'s header comment advertises `zig build run test`; there is no `test` step
   (`error: no such step: test`). Either add a real `test` step (nice: it makes C1's fix
   trivial) or fix the comment.
2. No VCS in the workspace (`.git` absent), so AC-1's "`probe/RESULTS.md` is committed" cannot
   be verified, and `.zig-cache/`, `zig-out/`, `zig-pkg/` sit in the tree with no `.gitignore`.
   Note `zig-pkg/` *should* be committed (it is what makes the build offline-capable);
   `.zig-cache/` and `zig-out/` should not.
3. `src/mapping_matrix.c` is in `core` but is only referenced by multistream/projection — an
   S5 trimming candidate (upstream keeps it in `OPUS_SOURCES`, so this is harmless, but S5 asks
   for evidence-driven trimming and none was recorded either way).
4. T1's `nm`/`ldd` artifact checks run only inside `cross-check`, never for a plain
   `zig build` host archive. Cheap to add.
5. Probe C3 and C5 are manual (RESULTS.md says "inspected the emitted `opus_c.zig`"; warnings are
   only "shown"). Since RESULTS.md is the audit trail for the pin, automate both: grep the emitted
   module for the macro shape, and fail the probe step if translate-c emits any warning. C1/C2 are
   built but not run — acceptable under "compile-only", but say so in the step name.
6. `mapError` maps unknown negative codes to `InternalError`; README says codes map "1:1". Fine,
   but state the fallback.
7. `tests/signal.zig` documents the packet-file framing as big-endian (that's the *hash* framing)
   while `tests/harness.zig` uses little-endian on disk. Both correct, easy to misread.

---

## E. Requested actions

**Must (before acceptance)**
1. Correct REPORT §1; raise S1 (opus 1.6/1.6.1 exist) to the owner and record the decision
   (re-pin to 1.6.1 or an explicit waiver). (B1)
2. Make the installed `libopus.a` linkable by an external C consumer in the default build, and
   add a step/test that proves it. (B2)
3. Owner sign-off on the translate-c URL/name (B-0), and re-probe or record a decision for 2.0.2. (B3)
4. Fix REPORT D7's explanation (deterministic cosmetic artifact, not a race) and remove the test
   `debug.print` that triggers it. (C1)

**Should**
5. Add `"third_party"` to `.paths`. (C2)
6. Tighten `T2_MAX_DIFF` (~4000) with a justification of the 1000→8000 change; check both channels
   in T2. (C3)
7. Add the missing T4 cases (`pcm.len % channels`, corrupt packet, empty-packet PLC). (C4)
8. Compile the wrapper/`opus_c` for aarch64; automate the aarch64 artifact checks. (C5)
9. Make `c/main.c` use `<opus/opus.h>` and fix the two lying comments. (C6)
10. Fix the REPORT date and the `src/custom.c` attribution in D2 and `cross_runner.zig`. (C7, C8)

**Nice**
11. `zig build test` step; `.gitignore` + commit `zig-pkg/`; automate probe C3/C5; run the nm/ldd
    checks on the host archive; consider dropping `src/mapping_matrix.c` from `core`.

---

## F. Reproduction commands (reviewer)

```sh
# upstream integrity
curl -sL https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz | sha256sum   # 65c1d2f7…7ce1
tar xzf opus-1.5.2.tar.gz && diff -r opus-1.5.2 third_party/opus                 # no differences
curl -sL https://downloads.xiph.org/releases/opus/ | grep -oE 'opus-1\.[0-9.]+\.tar\.gz'  # 1.6, 1.6.1

# clean, cold, offline
tar cf - --exclude=.zig-cache --exclude=zig-out . | (tar xf -)                   # into a fresh dir
unshare -rn bash -c 'cd <fresh> && ZIG_GLOBAL_CACHE_DIR=/tmp/offline-cache zig build'   # exit 0

# suites
zig build                                   # 9/9
zig build cross-check --summary all         # 66/66 steps, 45/45 tests
zig build -Dtarget=aarch64-linux-gnu        # 138 objects, 6 NEON, AArch64 C example
zig build -Dcpu=x86_64_v{2,3,4}             # 141 / 144 / 144 objects

# external consumer (fails in Debug, OK in ReleaseFast/ReleaseSafe)  -> finding B2
zig cc -O2 -I zig-out/include consumer.c zig-out/lib/libopus.a -lm

# SIMD dispatch is live
nm --undefined-only $(find .zig-cache -name 'libopus_v3.a'|head -1) | grep -E 'avx2|sse4_1'

# cosmetic "failed command" artifact (Zig 0.17), reproducible with one passing test
#   test "ok" { std.debug.print("x\n", .{}); }   ->  "+- run test w" + "failed command: …", exit 0
```

---

# Round 2 — the `examples/wavopus` fix stack (`1d0c7e9..3d478a2`)

Reviewed from fresh clones of `HEAD = 3d478a2 examples: docs - entry point note, .zop
naming, corrected test descriptions` (`/tmp/zv4`, `/tmp/zv5`, `/tmp/zv6`), cold global
caches, every build under `unshare -rn` (no network). Zig 0.17.0.

Commit stack under review: `1d0c7e9` (package/module consumability), `e46604f` (wavopus
CLI), `c20bf9b` (run the tests, `.gitignore`, drop the duplicate pin, root `examples`
step), `ba4b0ee` (WAV parser hardening), `31f5486` (`.zop` v2: pre-skip header, aligned
decode, 120 ms buffer), `3d478a2` (docs).

## G. Green — reviewer-reported fixes I reproduced

| Claim | Reproduced evidence |
| --- | --- |
| `zig build test` runs the example tests | `1/13 … 13/13 … All 13 tests passed.` from the example's own test binary; names match the README list |
| example failures now break the root build | sabotaged `container: header round trip` (`312`→`999`): `zig build examples` → `examples transitive failure`, `1/3 steps succeeded`, exit `1` |
| crafted WAVs no longer panic | `channels=0`/`channels=6` → `wavopus: mono or stereo only` (exit 1); `rate=0` → `error: BadWave`; float tag → `only 16-bit PCM WAV…`; 24-bit → same. No `SIGABRT`, no `division by zero` |
| hostile `.zop` | `ch=0`, `ch=200` → `channels must be 1 or 2`; `rate=0`, `rate=96000` → the `-r` message; `trunc_hdr`/`badlen` → exit 1; no panics |
| argument handling | third positional rejected: `encode takes exactly two paths (found 3)`; unknown command → usage, exit 2; `-b` out of range → usage, exit 2; empty `data` chunk → `input WAV has no samples`, exit 2 |
| 120 ms decode buffer | `frame = rate/1000*120*channels`; their `60 ms packets decode` test passes; a 0-length packet is accepted as DTX/PLC (adds 120 ms) |
| pre-skip value is the right total delay at 48 kHz | untrimmed decode of a click: peak index **312** at 32 kbps (TOC config 15, hybrid) *and* 510 kbps (TOC config 31, CELT-only, also with CTL 4028 forced) = `OPUS_GET_LOOKAHEAD`; after the drop the click lands at index 0 for 32/128/510 kbps mono **and** stereo. RFC 7845's `lookahead+120` (=432) is **not** what libopus costs for 20 ms frames — measured, so storing only `getLookahead()` is correct here |
| `.gitignore` glued line fixed | `probe/zig-out/` on its own line; `examples/wavopus/zig-pkg/` ignored; root `zig-pkg/` still tracked (114 files) |
| duplicate `translate_c` pin removed | example `.zon` has only `.zopus = .{ .path = "../../" }`; cold **offline** example build succeeds and still materialises `translate_c-2.0.2-Q_BUWvBNBwBgPKQJPblip6M7AHNK_IPNPmyv4rSIQMQc` + `aro-0.0.0-…` |
| migration still green | cold offline `zig build` → `external consumer ok enc=3 dec=960 version=libopus 1.6.1`; `cross-check` → `enc=3a30938d9da32aec dec=532ffee0a473b88f` (baseline/v2), `ab3865ee919a0af7`/`bc45ce9033974921` (v3/v4), `d482a27c562e76c3`/`ca1cb99eab7b4ede` (reference); T7 `1/1/1/1/0` (threshold 8); T8 `20.60/20.60/20.61/20.61/20.60 dB`; T3-ext + T1 OK; `zig build test` exit 0 |
| aarch64 evidence | `zig build -Dtarget=aarch64-linux-gnu aarch64-check` cold offline → machine type AArch64, 6 NEON objects, required symbols, forbidden set, static linkage all OK. (The step exists only for aarch64 targets — bare `zig build aarch64-check` says `no such step`; not a regression, but the docstring should show the `-Dtarget`.) |
| repo state | clean tree, `git describe` = `0.17-1.6.1-10-g3d478a2`, 20 commits above `baseline-1.5.2`, tags `baseline-1.5.2`/`1.6.1` intact |

## H. Must fix

### H1 — `WAVE_FORMAT_EXTENSIBLE` detection is two bytes off; real extensible files are still rejected

`examples/wavopus/src/main.zig:336-338`:

```zig
if (audio_fmt != 1 and !(
    audio_fmt == 0xFFFE and body.len >= 38 and
    body[22] == 1 and body[23] == 0
)) return error.NotPcm;
```

`WAVEFORMATEXTENSIBLE` is `WAVEFORMATEX` (**18 bytes — 16 plus `cbSize`**) +
`Samples.wValidBitsPerSample` (2, offset 18) + `dwChannelMask` (4, offset 20) +
`SubFormat` GUID (16, **offset 24**) ⇒ a 40-byte `fmt` body with `cbSize = 22`
("the `cbSize` member must be at least 22"; Microsoft, `mmreg.h` /
`WAVEFORMATEXTENSIBLE`; DirectXTK wiki: "*`WAVE_FORMAT_EXTENSIBLE` with a `cbSize` of 22
for a total of 40 bytes*"). Offset 22 is the top half of `dwChannelMask`, so `body[22]==1`
tests the **channel mask**, not the sub-format.

Reproduced against a spec-conformant file (`0xFFFE`, `cbSize=22`, valid bits 16, mask
`0x3`, GUID `00000001-0000-0010-8000-00aa00389b71`, 16-bit stereo 48 kHz):

```
wavopus encode ext_pcm_stereo.wav e.zop
error: NotPcm
examples/wavopus/src/main.zig:338:20 in parse
wavopus: only 16-bit PCM WAV is supported (no float/8-bit/IMA)   # also misleading
exit=1
```

Same for `mask=0x4` mono. The two unit tests do not catch this because the fixture
`buildWav` repeats the mistake (`fmt` size `38`, GUID written at 22), and because a real
file with mask 3 has `body[22] == 0x00`, the *"non-PCM sub-format rejected"* test also
passes for the wrong reason. The README claim "*including `WAVE_FORMAT_EXTENSIBLE` with a
PCM sub-format*" is therefore currently false for files produced by real encoders
(surround/24-bit/float writers emit exactly this layout).

Fix: `body.len >= 40`, read `cbSize` at 16 if you want to be strict, and test
`body[24] == 1 and body[25] == 0`; fix the fixture to emit `cbSize=22`/40 bytes; make the
non-PCM case use a **non-zero channel mask** so the rejection is exercised for the right
reason. (If you want to keep accepting the 38-byte `cbSize`-less variant, say so
explicitly — it is a non-standard layout, not the spec one.) Note the file's own comments
already disagree: `:318` says "40-byte body", `:335` says "38-byte body".

### H2 — pre-skip is not scaled to the decode rate, so `-r` misaligns (or eats) the head

`examples/wavopus/src/main.zig:290`:

```zig
const start: usize = @min(@as(usize, preskip) * channels, pcm.items.len);
```

The header records the pre-skip at the **encode** rate (always 48 kHz), but the drop is
counted in **output-rate** samples. Measured, click at input sample 9600 (200 ms),
`.zop` pre-skip 312:

| `decode -r` | out samples | expected click idx | measured peak idx | delta |
| --- | --- | --- | --- | --- |
| 48000 | 47688 (993.5 ms) | 9600 | 9600 | **0** ✓ |
| 24000 | 23688 (987.0 ms) | 4800 | 4644 | −156 samples (−6.5 ms) |
| 8000  | 7688 (961.0 ms)  | 1600 | 1340 | −260 samples (−32.5 ms) |

Worse for content at the very start: the 1 s impulse-at-`t=0` file decoded at 8 kHz loses
the transient entirely (peak amplitude 25 out of an input 12000; reported duration 961.0 ms
instead of ≈994.8 ms). The README/root README's "sample-aligned" wording is only true at
the recorded rate.

Fix: `drop = hdr.preskip * out_rate / 48000` (and say in the container comment that the
pre-skip field is expressed at the encode rate), or carry an explicit `preskip_rate` u32
and bump the magic to `ZOPUS2`.

## I. Nits

1. Stale name in one error string after the rename: `wavopus: encode needs <in.wav> <out.opus>`.
2. Container errors print a raw Zig trace in Debug (3 frames) where WAV errors get a
   friendly line: `readHeader` `:249`, `decodeData` `:284`. Catch `error.BadOpusFile` in
   `decode` the way `readWav` maps parse errors.
3. No sanity bound on a hostile `preskip`: `preskip = 0xFFFFFFFF` → exit `0`, an empty
   WAV, and `pre-skip 4294967295 samples dropped`. Clamp with a warning, or reject.
4. `frame_ms` is written (`:124`, `:244`) and parsed (`:254`) but never used — validate it
   against the packet framing or drop it from the documented header.
5. Root `examples` step spawns `"zig"` from `PATH` (`build.zig:147,149`); use
   `b.graph.zig_exe`. Repro: `PATH=/usr/bin:/bin <abs-zig> build examples` → both child
   steps fail to spawn, exit 1. It also rebuilds the whole library a second time and does
   not inherit the parent's `-Doptimize`/`-Dsimd` — acceptable as a guard, worth a comment.
6. Example `.zon` `.paths` omits `README.md` (only matters if the package is published).
7. `writeWav`'s `@intCast(36 + data_bytes.len)` traps past 4 GiB output — one-line
   `BadWave` guard would make the demo honest.
8. `tests/aarch64_check.zig`'s docstring advertises `zig build aarch64-check` without the
   required `-Dtarget=aarch64-linux-gnu`.

## J. Suggested order

1. H1: fix the sub-format offset + `body.len >= 40`; fix `buildWav` to write `cbSize=22` /
   40-byte body; re-point the two extensible tests (non-PCM case with a non-zero mask);
   add one test for the standard 40-byte layout; keep the README claim only after that.
2. H2: scale the pre-skip by `out_rate / 48000`; add a test that encodes at 48 kHz, decodes
   at 8/24 kHz, and asserts the peak/click index; document the field's unit.
3. Nits 1–4 in one docs/UX commit; nit 5 (`b.graph.zig_exe`) in the root-build commit.

---

# Round 3 — the second-pass fixes (`3b8eb30..45f8b30`), re-verified

Fresh clone of `HEAD = 45f8b30 READMEs: header field is reserved, pre-skip is rate-scaled`
(`/tmp/zv7`, plus `/tmp/zv8` with `zig-pkg/` deleted for the dependency-store probe), cold
local caches, `ZIG_GLOBAL_CACHE_DIR` pointed at fresh dirs, offline runs under `unshare -rn`.
Library sources untouched since `3d478a2` (`git diff --stat 3d478a2..45f8b30`: 2 READMEs,
`doc/REVIEW.md`, `examples/wavopus/src/main.zig`, `build.zig`).

## K. Both round-2 defects are fixed — reproduced

**H1 (extensible layout).** Parser now requires `body.len >= 40`,
`readU16le(body[16..18]) == 22`, `body[24] == 1 && body[25] == 0`; the fixture writes
`cbSize=22` / 40-byte body; a hand-built spec fixture test (independent of `buildWav`)
pins it. My own probes against files written by `struct.pack` (not by their code):

| input (all `wFormatTag=0xFFFE`, 48 kHz) | result |
| --- | --- |
| 40-byte body, `cbSize=22`, mask `0x3`, GUID `00000001-0000-0010-8000-00aa00389b71`, 16-bit stereo | `wrote 2 frames … stereo` ✓ (was `error: NotPcm`) |
| same, mono, mask `0x4` | encodes ✓ |
| IEEE-float GUID (`00000003-…`) | `only 16-bit PCM WAV is supported` ✓ (rejected on the GUID) |
| 24-bit container | `Not16BitPcm` message ✓ |

**H2 (pre-skip scaling).** `scalePreskip = preskip * rate / 48000`. Click at input sample
9600 (200 ms), `.zop` pre-skip 312:

| `decode -r` | reported drop | out samples | expected click idx | measured peak idx | delta |
| --- | --- | --- | --- | --- | --- |
| 48000 | 312 | 47688 (993.5 ms) | 9600 | 9600 | **0** |
| 24000 | 156 | 23844 (993.5 ms) | 4800 | 4800 | **0** |
| 16000 | 104 | 15896 (993.5 ms) | 3200 | 3200 | **0** |
| 12000 | 78  | 11922 (993.5 ms) | 2400 | 2400 | **0** |
| 8000  | 52  | 7948 (993.5 ms)  | 1600 | 1600 | **0** |

The `t=0` click decoded at 8 kHz now survives (peak 5206 at index 0 — attenuated by the
32 kbps narrowband path, present). The channel multiplier is right too: a stereo stream
decoded `-r 8000` drops 104 elements (52 frames × 2), and `-r 8000 -c 1` drops 52 while
down-mixing (exit 0).

**Nits from §I, all verified fixed:** `preskip=0xFFFFFFFF` and `preskip=100000` → exit 1
with `wavopus: not a .zop file (truncated stream, corrupt header, or pre-skip eats the whole
stream)`; `frame_ms` is now a reserved byte (written 0, non-zero rejected) with a pinned
test; `readHeader`/`decodeData` failures print a one-line message before the error trace;
usage says `<out.zop>`; the root `examples` step spawns `b.graph.zig_exe` — with
`PATH=/usr/bin:/bin` and network it is exit `0`.
Tests: **17/17** execute and pass (`All 17 tests passed.`), the four new ones being
spec-extensible parse, reserved-byte rejection, `preskip=0xFFFFFFFF`, preskip scaling.

**Migration matrix at `45f8b30`** (offline, cold local cache): `zig build` →
`external consumer ok enc=3 dec=960 version=libopus 1.6.1`; `zig build test` exit 0;
`zig build cross-check` → `T7 1/1/1/1/0` (threshold 8), `T8 … 20.60 dB`,
`T3 baseline/v2 = 3a30938d9da32aec / 532ffee0a473b88f`, `v3/v4 = ab3865ee919a0af7 /
bc45ce9033974921`; `zig build -Dtarget=aarch64-linux-gnu aarch64-check` → all 5 checks OK.
Tree clean after a networked `zig build examples`.

## L. New must-fix — `zig build examples` is not offline-capable from a fresh clone

```
$ git clone … && cd zopus                      # zig-pkg/ is tracked, so the store is present
$ unshare -rn zig build examples               # ZIG_GLOBAL_CACHE_DIR=<fresh>
../../build.zig.zon:36:20: error: unable to discover remote git server capabilities: NameServerFailure
    .url = "git+https://codeberg.org/ziglang/translate-c#c110300…",
examples transitive failure          exit=1
```

Isolated cause (each varied one factor):

| condition | `zig build examples` |
| --- | --- |
| fresh clone, cold global cache, **offline** | **exit 1** (dep fetch) |
| fresh clone, cold global cache, **online** | exit 0 |
| after a successful offline root `zig build` with the *same* global cache, offline | exit 1 — the root's vendored store is never copied into the global cache |
| root `zig build` offline with `zig-pkg/` deleted | exit 1 — proves the root build resolves the pin from `<build root>/zig-pkg` |

Zig looks for the vendored store relative to the **build root of the project being built**.
The root repo tracks `zig-pkg/`, but the example's build root is `examples/wavopus/`, whose
`zig-pkg/` is git-ignored — so a path-dependency consumer (the example, or any user of
`zopus`) must fetch `translate_c` from the network the first time. That does not affect the
library build/tests/cross-check (still fully offline ✓), but it contradicts two claims:
the READMEs advertise `zig build examples` unconditionally, and `examples/wavopus/README.md`
says the example "builds everything it needs into `examples/wavopus/.zig-cache`".

Fix options, in my order of preference:
1. **Drop the nested build.** Compile `examples/wavopus/src/main.zig` inside the root build
   graph (root `zopus` module + `root_mod.linkLibrary`), and run its tests with
   `addRunArtifact` like the root tests. No subprocess, no second dependency resolution, no
   duplicated library build, and it inherits `-Doptimize`/`-Dsimd`. Keep
   `examples/wavopus/build.zig(.zon)` as the standalone/consumer demo (online, as now).
2. **Seed the store**: make the root step depend on a step that
   `cp -a zig-pkg examples/wavopus/zig-pkg` (or symlinks it) before the child build.
3. **Minimum**: document it — one sentence in both READMEs ("the example resolves
   `translate_c` from the network on first build; the library itself stays fully offline"),
   and fix the "builds everything it needs" sentence.

## M. Nits (new, low severity)

1. `readU16le(body[16..18]) == 22` is stricter than the spec ("the `cbSize` member must be
   **at least** 22"): a 16-bit extensible file with `cbSize=40` (extra bytes after the GUID)
   is rejected — probe `e_cbsize40.wav` → `only 16-bit PCM WAV is supported`. Use `>= 22`
   and ignore the tail, or say the exact-22 restriction out loud.
2. The sub-format test reads only `body[24..26]`: `0xFFFE` + `cbSize=22` +
   GUID `00070001-0000-0000-0000-000000000000` is accepted as PCM (probe encodes fine).
   Compare all 16 bytes against `KSDATAFORMAT_SUBTYPE_PCM` — the current form is a
   "checks less than the comment claims" trap for the next reader.
3. Rejecting `byte 15 != 0` under the unchanged `ZOPUS1` magic bricks `.zop` files written by
   the previous commit (they carry 20), and the message blames "bad magic, truncated header,
   or empty". If a reserved-must-be-zero rule is wanted, the honest signal is `ZOPUS2`; if
   the magic stays, at least name the reserved byte in the message.
4. `git describe` is now `0.17-1.6.1-14-g45f8b30` because **two** annotated tags sit on
   `318cda1` (`1.6.1` and `0.17-1.6.1`); `doc/plan-1.6.1.md:592-593` documents only `1.6.1`.
   See §N.

## N. On moving the tag — don't

`1.6.1` (and `0.17-1.6.1`) are annotated, carry the acceptance message, and are referenced by
`doc/plan-1.6.1.md:592-593` plus the recorded `git rev-list --count baseline-1.5.2..1.6.1 =
10` arithmetic; re-pointing an accepted-closure tag silently invalidates those numbers and
any verification someone re-runs against the report. If you want a marker for the example
work, add a *new* annotated tag at `45f8b30` (e.g. `examples-1`) and say in
`doc/REPORT.md`/`plan-1.6.1.md` that two tags (`1.6.1`, `0.17-1.6.1`) mark `318cda1`, so the
`git describe` output is expected.

## O. Suggested order

1. L: pick option 1 (root-graph example compile + `addRunArtifact` tests) — it also removes
   the double build and the `-Doptimize` blindness noted in §I.5; option 3's doc sentence in
   the same commit either way.
2. M1–M3 in one small commit (`>= 22`, full 16-byte GUID compare, magic/message honesty).
3. N: tag + docs note.
