# Phase 7a: branch net DIFF validation

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Status: **done (2026-11-30).** Recommendation: **CONDITIONAL**. The strict pre-registered rule yields
NO-GO, because of one write-path window; the deviation is argued in "Verdict". The criteria section
below was written before the main suite and is unchanged. Detailed numbers:
[`BRANCH_NET_DIFF_BENCHMARK_RESULTS.md`](BRANCH_NET_DIFF_BENCHMARK_RESULTS.md). Earlier research,
kept as is: [`BRANCH_NET_DIFF_RESEARCH.md`](BRANCH_NET_DIFF_RESEARCH.md) and
[`BRANCH_NET_DIFF_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_BENCHMARK_PLAN.md).

Labels: **[F]** verified fact (code or exact count); **[Ms]** measured timing (prototype, one
laptop, not idle); **[Mo]** model; **[H]** hypothesis; **[R]** recommendation.

## Summary

* **[F] Correctness holds.** 697,224 fuzz DIFF comparisons, 1,140 directed comparisons and
  174,306 LIMIT checks, over 5 hash configurations and nested forks with deletions, showed 0
  mismatches against an independent oracle. 10 of 10 deliberate defects were caught. DIFF
  allocates nothing.
* **[F] Memory behaves exactly as derived.** Origins pin 0 bytes unless both the parent and the
  derivative diverge, or a parent is deleted. Then they pin what the parent superseded: 0.69 /
  6.3 / 48 MB after 10k / 100k / 1M writes on each side of a 105 MB tree. Pinning does not grow
  with the number of derivatives of one snapshot. Every deletion reclaims exactly.
* **[Ms] DIFF is fast at low divergence, but less so than modelled.** At 1M keys, cold:
  * 42 ns untouched; 342 µs at 0.1%; 2.3 ms at 1%; 12 ms at 10%; 59 ms when everything changed;
  * against a full comparison: 93x, 14x, 3x and 1x;
  * the model's work counts are exact to 1%, but a sparse cold object costs ~4x a dense one, so the
    model's 393x / 50x became 93x / 14x;
  * LIMIT 100 answers in 3-30 µs even at 10M keys.
* **[F]/[Ms] Write cost appears only where reference counts predict it.** Wherever an origin
  changes no ownership, the counts are identical. Where it keeps the fork version shared, the writer
  stays on the post-fork curve: up to 1.6x in the first 1k writes, about 1.1-1.3x until 100k,
  then gone. This happens when the parent is deleted, when the parent rewrote the data, and when
  **the derivative rewrote the data and the parent then writes**; the last case was not predicted
  by the research.
* **[F] Adopting it edits 8 existing production tests, 3 test fixtures and the server's error
  mapping.** No correctness check of the existing suite fails once origins are counted as owners.

## Results by criterion

| Criterion | Threshold | Measured | Verdict |
|---|---|---|---|
| C1 oracle | 0 mismatches | 0 in 697,224 + 1,140 comparisons; 10 / 10 mutants caught | **pass** |
| C2 integrity | all checks pass | `checkIndex`, `checkStructure` and origin digest in 32,400 + 220 checks; teardown 0 bytes | **pass** |
| C3 `DIFF main`, LIMIT | exact | `NotDerivative` always; 174,306 + 285 LIMIT checks exact (incl. `more = 0` at exactly L changes) | **pass** |
| C4 allocations | 0 | 0 in every check and every timed scenario | **pass** |
| P1 untouched | ≤ 1 µs | 42 ns (≈ one timer tick) | **pass** |
| P2 B2/B0 | ≥ 100x at 0.1%, ≥ 10x at 1% | 92.8x (repeat 88x; 10M: 68.7x; 100k: 76x) at 0.1%; 13.8x at 1% | **fail** at 0.1%, pass at 1% |
| P3 absolute | ≤ 1 ms at 0.1%, ≤ 10 ms at 1% | 342 µs; 2.28 ms | **pass** |
| P4 LIMIT 100, all changed | ≤ 1 ms | 8.3 µs (1M), 30 µs (10M, 10% changed) | **pass** |
| P5 B0 vs B2 overhead | ≤ 1.25x | ≤ 1.02x cold (repeat 1.05x); one warm cell at 1.6x did not reproduce | **pass** |
| P6 fixed 1k across 100k / 1M / 10M | within 3x | 3.54x cold (181 / 340 / 641 µs), 2.9x warm | **fail** (narrowly) |
| M1 | 0 when idle or one side writes | 0 in every such row | **pass** |
| M2 | two methods agree exactly | 90 / 90 records equal to the byte | **pass** |
| M3 | no multiplication by K | K = 1 / 10 / 100: 1.78 / 0.28 / 0.28 MB | **pass** |
| M4 | equal after deletions; 0 at the end | equal in every row; 0 | **pass** |
| W0 noise floor | — | prod/ctl per window 0.897-1.127 | measured |
| W1 identical-refcount arms | counts exact; time within t in every window | counts identical in all 33 windows; time within t in 32 / 33; DEL `base` 0-1k at +6.2% (t = 5%), **reproduced at +6.6%**; every later window of that arm within ±2.3% | **fail** (timing, 1 window) |
| W2 predicted-difference arms | reported, explained; not slower than the fork arm by more than t | explained by in-place counts identical to the fork arm; never slower than the fork arm; worst 1.61x (> 2x would trigger CONDITIONAL) | **pass** |
| W3 BRANCH+DELBRANCH | ≤ 10 ns extra | 32.6 vs 33.0 ns | **pass** |
| X1 size | ≤ ~60 engine lines, ≤ ~250 traversal | 30 lifecycle + 41 DIFF entry point (+ 8 test-only); 188 traversal | **pass** (63 lines without the test-only part) |
| X2 tests to edit | only one-reference and regain tests | in substance yes, but more than predicted: 8 tests, 3 fixtures, 3 relaxed checks, plus `commands.zig`; one new behavioural category (the *parent* no longer regains exclusivity after the derivative writes) | **pass in substance**; prediction incomplete |


## Pre-registered criteria (written 2026-11-29, before the main suite)

Definitions:
* *B0*: the structural DIFF (skip equal tables and raw slots).
* *B2*: the aligned naive comparison (byte-compare every entry).
* *B3*: the lookup naive comparison (enumerate one side, `get` in the other, then the reverse).
* *ctl*: a generated copy of the production engine, unchanged.
* *origin*: the same copy with `origin_root` retention.
* *prod*: `src/engine` itself.
* "Cold": caches flushed by streaming a 256 MiB buffer before each timed call.
* Timings are medians.

### Correctness: all must hold, otherwise NO-GO

* **C1** B0, and B1, B2, B3, equal the independent oracle (model maps kept by the harness) exactly
  in every check: directed cases and a randomized fuzz over 5 hash configurations (64-bit, 12-bit,
  10-bit, 3-bit, all-colliding) with multiple branches, nested forks and branch deletions. Zero
  mismatches.
* **C2** In every check: `checkIndex` (exact refcounts, no leak, origins included) and
  `checkStructure` pass; every origin's `physicalDigest` equals its value at the fork; after all
  branches are deleted, live bytes are 0.
* **C3** `DIFF main` returns `NotDerivative`. With LIMIT L: `min(L, total)` changes are reported,
  all of them correct, and `more` is exactly `total > L`.
* **C4** DIFF makes 0 allocations.

### DIFF performance, 1M keys, cold

* **P1** Untouched derivative: ≤ 1 µs.
* **P2** B2 / B0 ≥ 100x at 0.1% changed keys and ≥ 10x at 1%.
* **P3** B0 ≤ 1 ms at 0.1% (1k keys) and ≤ 10 ms at 1% (10k keys). These are lock-hold budgets
  well below the ~50 ms release pause of L35.
* **P4** `LIMIT 100` on a branch with every key changed: ≤ 1 ms (early termination works).
* **P5** B0 is never more than 1.25x slower than B2 in any scenario (bounded overhead at high
  divergence).
* **P6** A fixed 1,000 changed keys costs within 3x across n = 100k, 1M and 10M (cost follows
  divergence, not size).

### Memory retention (`Stats.liveBytes`, exact)

* **M1** Bytes pinned by origins are 0 when parent and derivative are idle, and when only the
  derivative writes.
* **M2** Pinned bytes measured two independent ways agree exactly:
  (a) `census(all roots incl. origins) − census(current roots)` in the origin engine;
  (b) `live(origin engine) − live(ctl engine)` after the identical operation sequence.
* **M3** K derivatives forked from one snapshot pin what one derivative pins (no multiplication by
  K).
* **M4** After the derivatives are deleted, live bytes equal the ctl engine's. After every branch
  is deleted, 0.

### Write path (SET and DEL, ≥ 3 processes per binary, rotated)

* **W0** prod vs ctl: the noise floor of a generated copy. It defines the tolerance
  `t = max(5%, |prod/ctl − 1|)` per window.
* **W1** Arms where the reference-count pattern is predicted identical (unforked base; fork with
  the parent alive; parent writing with the fork alive): origin/ctl within `t` in every window, and
  **exactly** equal allocations, bytes and in-place counts.
* **W2** Arms where a difference is predicted (parent deleted; parent rewrote the data; many
  retained snapshots): the penalty is reported and must be explained by the in-place counts. The
  derivative's writes after a parent deletion must not be slower than the same writes with the
  parent alive (fork arm) by more than `t`.
* **W3** `BRANCH` + `DELBRANCH` cost: ≤ 10 ns extra per pair.

### Complexity

* **X1** The prototype's engine change is ≤ ~60 lines and touches no write path, `Stats` or node
  layout. The DIFF traversal is ≤ ~250 lines.
* **X2** The existing production tests that would need editing are only those that encode "one root
  reference per branch" or "a fork regains exclusivity when its parent is dropped".

### Decision rule

* **GO**: C1-C4, M1-M4, W1, W3, X1, X2 and P1-P5 hold.
* **CONDITIONAL**: correctness, memory and W1 hold, but a P criterion fails at some scale, or the W2
  penalties are large (> 2x in some window). Proceed only with stated constraints.
* **NO-GO**: any C fails, W1 fails (an origin costs something where it should not), or M2/M4 fail
  (reclamation not exact).
* Product value is not measured here. Even a GO says only that the costs are acceptable, not that
  the feature is wanted.

## Methodology (written before the results)

### What was built, and how it differs from production

All experiment code is under `bench/` (none under `src/`). Generated code lives in the git-ignored
`bench/build/profile/netdiff/`.

| File | Role |
|---|---|
| `bench/profile/harness/make_experiment_netdiff.py` | Generates two module trees from `src/engine/` (production is only read). Every patch is anchored on an exact production string that must match once |
| `bench/profile/harness/netdiff_profile.zig` | Harness: modes `selftest`, `diff`, `diffcol`, `mem`, `write`, `forkcost` |
| `bench/profile/harness/netdiff_mutants.py` | Mutation survey: 10 deliberate defects, each must make `selftest` fail |
| `bench/profile/netdiff_bench.sh` | Build (4 binaries) and the full suite |
| `bench/profile/summarize_netdiff.py` | Tables from the raw `R` records |
| `bench/profile/results/netdiff/run1/` | Raw records of the reported run |

Generated trees:

* **`ctl/`**: `engine.zig`, `branch.zig` and `index.zig` byte-identical to production (`cmp` in the
  build step). `trie_index.zig` is production plus an appended, unreferenced DIFF section. Zig
  compiles only referenced code, so ctl's write path is production's.
* **`origin/`**: as ctl, plus:
  * `branch.zig`: `origin: ?Root` (2 lines).
  * `engine.zig`, 71 added lines:
    * lifecycle (30): `createBranch` stores `origin = source.root` and retains twice; `main` gets
      `origin = null`; `deleteBranch` and `deinit` release the origin; `collectRoots` returns
      roots and origins, so `checkIndex` counts origins as owners;
    * `NotDerivative` error;
    * test-only `initWithOptions` (hash function);
    * the DIFF entry point (`diffRoots`, `diff(name, limit, ctx, emit)` returning `more`, 41 lines).
  * `Engine.set` / `Engine.del`, all index mutation code, `Stats` and the node layout are unchanged.
* **The DIFF traversal** (appended to `trie_index.zig`, 188 non-comment lines): `diffExp` with
  comptime variants `b0` (structural), `b1` (no table skipping) and `b2` (no pointer equality,
  the aligned naive comparison); `diffLookupExp` (B3: enumerate one side and `get` in the other,
  both ways); optional work counters, compiled out when `counting = false`. No allocation, no
  `refs` write.

### Correctness method

* **Oracle:** independent model maps in the harness (`key id → value version` per branch, plus a
  copy of the parent's map taken at each fork). Expected net changes are computed from the two
  maps by value-byte equality. Keys and values have variable lengths, including the empty value.
* **Directed cases**, for each of 5 hash configurations and pool sizes 3 / 64 / 1000:
  * untouched (origin and current must be one table);
  * ADDED, UPDATED, REMOVED;
  * SET-back, insert+delete, delete+reinsert, same-value rewrite of every key;
  * empty current;
  * large divergence;
  * independent forks while the parent writes (the parent's writes must not appear);
  * a nested fork whose parent is deleted;
  * empty origin (fork of an empty `main`), and empty origin with empty current.
* **Fuzz:** 12 branch slots, random SET / DEL / SET-back / same-value rewrite / insert+delete /
  delete+reinsert / BRANCH (from any live branch) / DELBRANCH (any but `main`). Five hash
  configurations, key pools of 8 / 64 / 512 / 2000. A full check every 50 operations covers every
  live branch:
  * GET of every pool key against the model;
  * `checkIndex`;
  * `checkStructure` of current and origin;
  * the origin's `physicalDigest` against its fork-time value;
  * b0 / b1 / b2 / b3 against the oracle (exact set, no duplicates, 0 allocations);
  * `diff` with a random LIMIT (`min(L, total)` reported, `more == total > L`, all correct);
  * `DIFF main` → `NotDerivative`.
* **Large-scale runs:** every timed scenario is first verified untimed against the harness's record
  of touched keys (exact kinds and counts for every variant).
* **Engine teardown:** `Index.deinit` asserts 0 live bytes and 0 live root references, so a leaked
  origin fails every test.

### Benchmark method

* Apple A18 Pro, 8 GiB, macOS, Zig 0.17.1, ReleaseFast, libc malloc (as earlier reports).
* Keys are 16 B (`k%015d`, inserted in key order; their hashed positions are random relative to
  allocation order), values 64 B.
* **DIFF:** one populated `main` per size; per scenario `p = BRANCH main`, `exp = BRANCH p`,
  mutations on `exp` (`upd1par` also writes `p`).
  * Variants are rotated per repetition.
  * Cold = a 256 MiB buffer streamed before each call; warm = repeated calls for ≥ 5 ms, mean.
  * Work counts come from a separate counting run.
  * Allocations are counted by an allocator wrapper around the engine and by `Stats.allocs`.
* **Memory:** exact `Stats.liveBytes`, with `census` of all roots (origins included) vs current
  roots only. The same seeded operation sequence runs on ctl and origin.
* **Write path:** per arm a fresh engine: populate 1M, 50k warm-up updates, then 1M updates or
  300k deletes in 1,000-op timed batches. Side operations (dropping the parent, creating snapshots)
  happen untimed between batches.
  * Arms: `base` (no fork), `fork` (write the fork, parent alive), `forkmain` (write the parent,
    fork alive), `drop` (write the fork, parent deleted at 10k), `parentrw` (the parent first
    rewrites every key, then write the fork), `snaps` (write `main` while 10 snapshots are forked
    every 10k writes and each writes 1k keys of its own).
  * 5 processes per binary, binaries interleaved (prod, ctl, origin).


## Verdict

**Strict application of the pre-registered rule: NO-GO.** W1 fails in one window, reproducibly.
P2 and P6 also fail, which alone would mean CONDITIONAL.

**Recommendation: CONDITIONAL.** This deviates from the rule, for the following reasons:

* The failing window is the first 1,000 DELs of an engine that never forks. The total excess is
  about 15 ns × 1,000, once.
* All allocation, byte and in-place counts are identical in that arm, and every later window of
  the same arm is within ±2.3%.
* The same-code noise floor measured in this run (prod vs ctl) reaches ±12.7% per window. A 5%
  per-window tolerance on 1,000-op windows was too tight. This is a statement about the criterion,
  made after the fact, and is recorded as such. The threshold itself is not moved.
* The arm does execute slightly different code: every SET and DEL looks up its `Branch` in the
  branch map, and the origin `Branch` is larger (one `?Root` more). **[H]** A small early-window
  effect from that value size or from code layout is plausible but not verified. It must be
  re-measured with the production implementation, not waved away.

If you prefer the strict rule, the outcome is **NO-GO**. That is a legitimate reading.

### Is the extra invariant justified?

* **What it costs, measured:**
  * one more reference per derivative (BRANCH/DELBRANCH unchanged at about 33 ns);
  * memory only when both sides diverge or a parent is deleted, up to the parent's superseded part
    (48 MB after 1M writes each at 1M keys);
  * a write-path penalty only where ownership changes: up to 1.6x early, gone after ~100k writes;
    this includes `main`'s writes while an experiment branch that has rewritten data is alive;
  * editing tests that document the current ownership semantics.
* **What it buys, measured:** an exact net DIFF with zero allocations that is sub-millisecond for
  ≤ 0.1% changes and a few ms for 1% at 1M keys, and µs with LIMIT at any size.
* **Not measured, and decisive:** whether anyone needs it. No user evidence exists in the
  repository (see the earlier research, section 6).

### Conditions for proceeding to 7b

1. **LIMIT must always be bounded** (a server default and maximum). Without it, DIFF of a fully
   changed 1M branch is 59 ms, and 10M about 140-330 ms, under the global lock.
2. **Document that LIMIT bounds output, not work.** Divergent regions with no net change (no-op
   rewrites, churn) are walked fully: 2.4 ms at 1M and 30 ms at 10M for 1% no-op rewrites, with an
   empty result. A work budget would change the semantics and is an open question, not part of 7b.
3. **Accept, and document as limitations, the measured costs:** retention when both sides diverge
   or a parent is deleted; derivatives no longer regain in-place writes when their parent is
   deleted; **the parent no longer regains them after a derivative has rewritten data**; DIFF
   cost follows writes, not net changes.
4. **Explicit approval to edit the 8 tests and 3 fixtures listed in the results**, and to change
   TESTING.md invariant 3 ("one owner per branch" becomes "one owner per branch plus one per
   derivative").
5. **7b re-runs the established gates on the real implementation:** `zig build test` (both modes),
   `test-ownership` in all tiers, the mutation survey, `index_bench` A/B and `branch_bench`. It
   specifically re-checks the unforked SET/DEL path (the W1 window) and keeps `Branch` small if
   needed.
6. **Claims must use the measured figures,** not the model: about 90x / 14x / 3x / 1x against a
   full comparison at 0.1 / 1 / 10 / 100% of 1M keys, cold.

**Next phase [R], not started:**
* If you accept conditions 1-4: 7b, the production implementation under condition 5.
* If not, or without product evidence: defer DIFF. The prototype and these results remain the
  reference.

## Limitations of this experiment

* One laptop with background load (load average 1.4-2.8), not idle and not core-pinned. Timing
  differences below about 5-10% per window are within the same-code noise floor measured here.
* The prototype is a generated copy, not the eventual production code. Its `Branch` layout and
  `diff` entry point may differ from a 7b implementation.
* Only 16 B keys and 64 B values. The value-size sweep of the plan (1 KiB, 16 KiB) was not run, so
  the value-compare cost for large values is unmeasured.
* No Zipf workload for DIFF. By construction, DIFF cost depends on distinct written keys.
* Keys were inserted in key order; their hashed positions are random relative to allocation order.
* No server-level measurement: RESP encoding, the two-pass count, reply buffer and lock contention
  were not measured.
* The production-test run used a copied tree with minimal adaptations, not a finished 7b change.
* Warm timings loop for ≥ 5 ms; calls longer than that are measured over one or two iterations.
* The harness bug (positional stdout) invalidated the first `write`/`forkcost` data, which was
  re-run. The `childrw` arm and two repeats were added after the main suite; they are labelled as
  such and did not change any threshold.
