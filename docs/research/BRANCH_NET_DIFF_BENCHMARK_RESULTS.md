# Phase 7a: branch net DIFF, benchmark results

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Measured on a prototype (generated copies, see
[`BRANCH_NET_DIFF_VALIDATION.md`](BRANCH_NET_DIFF_VALIDATION.md), "Methodology"). These are **not**
production measurements. Analysis, criteria and the recommendation are in the validation document.

* **Machine and build:** Apple A18 Pro (6 cores), 8 GiB, macOS 26 (Darwin 25.6), on AC power;
  load average 1.4-2.8 during the runs (not idle). Zig 0.17.1, ReleaseFast (selftest
  ReleaseSafe), libc malloc. Commit `dc0f5e8` plus the uncommitted experiment files.
* **Raw records:** [`bench/profile/results/netdiff/run1/`](../../bench/profile/results/netdiff/run1/).
  Full generated tables in [`summary.md`](../../bench/profile/results/netdiff/run1/summary.md)
  (`python3 bench/profile/summarize_netdiff.py bench/profile/results/netdiff/run1`).
* **Reproduce:** `bench/profile/netdiff_bench.sh build && bench/profile/netdiff_bench.sh all <dir>`.
  Mutation survey: `python3 bench/profile/harness/netdiff_mutants.py 20 500`.
* **Run history, all kept in `run1/`:**
  1. The full suite ran once (`run1.log`).
  2. `forkcost` and `write` were invalid and were re-run (`rerun_write_env.txt`). In the first run
     the harness wrote stdout positionally, so the appending invocations (9 for `forkcost`, 15 per write file) overwrote each other
     and only the last survived. This is the trap of L89i, see L94.
  3. The arm `childrw` was added after the suite and run separately (`childrw_env.txt`).
  4. Two repeats were made to check reproducibility: `diff_repeat.txt` (1M: 0.1%, fixed 1k,
     100%) and `write_delete_base_repeat.txt`.

## 1. Correctness

| Check | Result |
|---|---|
| Directed cases (5 hash configurations × pool 3 / 64 / 1000, plus empty-origin cases) | all pass |
| Fuzz: 400 seeds × 4,000 ops, check every 50 ops (ReleaseSafe) | 32,400 full checks, **697,224** DIFF comparisons (b0, b1, b2, b3) and **174,306** LIMIT checks against the oracle: **0 mismatches** |
| Changes seen by the fuzz | 312,469 added, 135,123 updated, 88,188 removed; 38,669 checks with an empty net diff, 30,774 untouched branches |
| Structural cases hit (b0, fuzz) | 1,676,100 table pairs, 146,778 entry pairs, 11,049 one-sided subtrees, 45,475 entry-vs-table (entry in origin), 12,194 (entry in current), 110,023 bucket pairs |
| Origin `physicalDigest` unchanged; `checkIndex` (origins counted) and `checkStructure`; teardown 0 bytes / 0 refs | pass in every check |
| `DIFF main` | `NotDerivative` in every check |
| Allocations during DIFF | 0 in every fuzz check and every timed scenario (allocator wrapper and `Stats.allocs`) |
| Mutation survey (10 deliberate defects in traversal, LIMIT and origin lifecycle) | **10 / 10 caught** |

### Production test suite against the origin engine

The production tests were run on a git-ignored copy (`bench/build/profile/netdiff/xtree/`) with the
origin `engine.zig` / `branch.zig`, `zig build test -Doptimize=ReleaseSafe`.

| Step | Result |
|---|---|
| As is | does not compile: `commands.zig` must map `NotDerivative`; 3 test fixtures build `Branch` literals (`inplace_del_test.zig:131`, `inplace_insert_test.zig:136`, `ownership_test.zig:100`) |
| + `origin` default `null` and the error mapping (copy only) | 269 / 284 pass, 15 fail |
| + the root-reference invariant relaxed to "branches + derivatives" in `ownership_test` (fuzz, sweep), `branch_isolation_test`, and `checkIndex` instead of a hand-made root list in `inplace_test` | **276 / 284 pass**; the ownership fuzz with witnesses and allocation failures, the allocation-failure sweep and all model tests pass |
| Remaining 8 failures | all encode the old ownership semantics (validation doc, X2) |

## 2. DIFF latency (b0 = structural; b1 = no table skipping; b2 = aligned naive; b3 = lookup naive)

### 1M keys, cold (caches flushed before each call), median of 7

| Scenario | Changes | b0 | b1 | b2 | b3 | b2/b0 | b3/b0 |
|---|---:|---:|---:|---:|---:|---:|---:|
| untouched | 0 | 42 ns | 42 ns | 31.6 ms | 94.2 ms | 752,488x | |
| 0.1% updated (1k) | 1,000 | 342 µs | 11.0 ms | 31.7 ms | 95.1 ms | **92.8x** | 278x |
| fixed 1k updated | 1,000 | 340 µs | 11.3 ms | 31.6 ms | 95.3 ms | 92.8x | 280x |
| 1% updated (10k) | 10,000 | 2.28 ms | 11.2 ms | 31.4 ms | 97.1 ms | **13.8x** | 42.5x |
| 1% mixed (⅓ update / delete / insert) | 10,000 | 2.12 ms | 11.1 ms | 31.8 ms | 96.2 ms | 15.0x | 45.3x |
| 1% updated + parent writes 1% | 10,000 | 2.28 ms | 11.4 ms | 31.9 ms | 96.1 ms | 14.0x | 42.1x |
| 10% updated | 100,000 | 11.9 ms | 17.3 ms | 35.8 ms | 110 ms | 3.0x | 9.3x |
| 50% updated | 500,000 | 27.4 ms | 30.2 ms | 37.2 ms | 121 ms | 1.4x | 4.4x |
| 100% updated | 1,000,000 | 58.9 ms | 59.1 ms | 57.9 ms | 256 ms | 1.0x | 4.4x |
| 100% deleted (empty current) | 1,000,000 | 16.4 ms | 16.2 ms | 16.4 ms | 20.5 ms | 1.0x | 1.2x |
| **no net change:** 1% same-value rewrite | 0 | 2.36 ms | 11.4 ms | 32.1 ms | 95.8 ms | 13.6x | |
| no net change: 1% SET then back | 0 | 2.31 ms | 11.4 ms | 31.6 ms | 95.8 ms | 13.7x | |
| no net change: 1% insert then delete | 0 | 1.39 ms | 11.2 ms | 31.7 ms | 95.3 ms | 22.8x | |
| no net change: 1% delete then reinsert | 0 | 2.34 ms | 11.6 ms | 32.2 ms | 97.0 ms | 13.8x | |

Repeat (`diff_repeat.txt`, same build, later):

| Scenario | b0 | b2 | b2/b0 |
|---|---:|---:|---:|
| 0.1% updated | 344 µs | 30.3 ms | 88x |
| fixed 1k | 345 µs | 30.6 ms | 88.5x |
| 100% updated | 64.7 ms | 61.3 ms | 0.95x |

Warm (repeated calls, mean), 1M keys:

| Scenario | b0 | b2/b0 |
|---|---:|---:|
| untouched | 17 ns | |
| 0.1% | 43 µs | 560x |
| 1% | 460 µs | 54x |
| 10% | 6.7 ms | 3.2x |

In the main run, b0 warm at 100% updated was 94.0 ms against 58.9 ms cold. That did not reproduce
(repeat: 65.5 ms warm, 64.7 ms cold) and is treated as a one-off.

### Scaling

| n | untouched | 0.1% | 1% | 10% | fixed 1k (cold / warm) | b2 full comparison |
|---:|---:|---:|---:|---:|---:|---:|
| 100k | 41 ns | 35.8 µs (100 keys, 76x) | 177 µs (15.0x) | 735 µs (4.1x) | 181 µs / 35 µs | 2.6 ms |
| 1M | 42 ns | 342 µs (92.8x) | 2.28 ms (13.8x) | 11.9 ms (3.0x) | 340 µs / 48 µs | 31.6 ms |
| 10M | 42 ns | 4.71 ms (10k keys, 68.7x) | 28.7 ms (14.1x) | 138 ms (2.4x) | 641 µs / 101 µs | 322 ms |

* **Fixed 1k changes, cold:** cost grows 3.5x from 100k to 10M (the path deepens: 1,678 → 2,266
  → 2,929 table pairs, plus colder misses). Warm: 2.9x.
* **10M, 1% no-op rewrite:** 30.0 ms with an empty result.

### Work: measured counts vs the model (`bench/profile/model_diff.py`)

| 1M keys | b0 table pairs | b0 objects read (2 × (pairs + entry pairs)) | model objects | b2 objects | object ratio | time ratio (cold) | ns per object cold, b0 / b2 |
|---|---:|---:|---:|---:|---:|---:|---|
| 0.1% | 2,302 | 6,604 | 6,656 | 2,616,386 | 396x | 92.8x | 51.7 / 12.1 |
| 1% | 16,124 | 52,248 | 52,290 | 2,616,386 | 50.1x | 13.8x | 43.7 / 12.0 |
| 10% | 91,967 | 383,934 | 383,956 | 2,616,386 | 6.8x | 3.0x | 30.9 / 13.7 |
| 100% | 308,193 | 2,616,386 | 2,616,164 | 2,616,386 | 1.0x | 1.0x | 22.5 / 22.1 |

The model's work prediction is accurate to within 1%. Its time prediction is not: a b0 object costs
3.5-6x more than a b2 object cold. That is a hypothesis about the mechanism, consistent with the
numbers: b0's accesses are sparse, dependent cache misses, while b2's dense walk gets
memory-level parallelism. So the time advantage is about ¼ of the object ratio at low divergence.

### LIMIT with early termination (engine entry point, cold, median)

| n | Scenario | LIMIT | Reported | `more` | Time |
|---:|---|---:|---:|---|---:|
| 1M | 10% updated | 100 | 100 | 1 | 18.8 µs |
| 1M | 10% updated | 10,000 | 10,000 | 1 | 1.23 ms |
| 1M | 100% updated | 100 | 100 | 1 | 8.3 µs |
| 1M | 100% updated | 10,000 | 10,000 | 1 | 513 µs |
| 1M | 100% deleted | 100 | 100 | 1 | 2.8 µs |
| 1M | 100% deleted | 10,000 | 10,000 | 1 | 145 µs |
| 10M | 10% updated | 100 | 100 | 1 | 30.3 µs |
| 10M | 10% updated | 10,000 | 10,000 | 1 | 4.45 ms |
| 100k | 10% updated | 10,000 | 10,000 | **0** (exactly 10,000 changes) | 650 µs |

LIMIT does **not** bound a walk through divergent regions without net changes: the 1M 1% no-op
rewrite takes 2.36 ms (10M: 30 ms) and reports nothing.

### Collision-heavy (cold, median of 5)

| Hash, n | Scenario | Changes | b0 | b2 | b2/b0 |
|---|---|---:|---:|---:|---:|
| 12-bit, 100k (4,096 buckets of ~24 behind chains) | untouched | 0 | 42 ns | 8.16 ms | |
| | 1,000 updated | 1,000 | 835 µs | 8.74 ms | 10.5x |
| | 1,000 same-value rewrites | 0 | 744 µs | 9.55 ms | 12.8x |
| 3-bit, 10k (8 buckets of ~1,250) | 100 updated | 100 | 4.51 ms | 15.5 ms | 3.4x |
| | 1,000 updated | 1,000 | 6.19 ms | 16.1 ms | 2.6x |
| all colliding, 2,000 (1 bucket) | 20 updated | 20 | 1.26 ms | 5.26 ms | 4.2x |
| | 1,000 updated | 1,000 | 4.75 ms | 5.34 ms | 1.1x |

A changed bucket of b entries costs O(b²) key comparisons; it is skipped entirely when unchanged.

## 3. Memory retention (1M keys, `Stats.liveBytes`, exact; identical operation sequence on both engines)

"Pinned" = `census(all roots incl. origins) − census(current roots)`. In every one of the 90
records it equals `live(origin) − live(ctl)` to the byte, and live bytes equal the census of all
roots (no leak).

| Scenario | ctl live | origin live | Pinned by origins |
|---|---:|---:|---:|
| base tree | 104.93 MB | 104.93 MB | 0 |
| 1. fork, both idle | 104.93 | 104.93 | **0** |
| 2. parent writes 10k / 100k / 1M (derivative idle) | 107.74 / 120.66 / 175.32 | same | **0** |
| 3. derivative writes 10k / 100k / 1M (parent idle) | 107.75 / 120.65 / 175.26 | same | **0** |
| 4. both write 10k / 100k / 1M each | 109.88 / 130.07 / 197.36 | 110.57 / 136.41 / 245.69 | **0.69 / 6.34 / 48.33 MB** |
| 5. nested: `p` writes w, `d` = BRANCH p writes w, `p` deleted (w = 10k / 100k / 1M) | 109.87 / 130.06 / 197.33 | 110.55 / 136.41 / 245.61 | **0.68 / 6.35 / 48.28 MB** |
| 6. K derivatives of one snapshot, each writes 10k, then the parent writes 100k: K = 1 / 10 / 100 (sequential phases on one engine) | 121.70 / 148.52 / 401.63 | 123.48 / 148.80 / 401.90 | 1.78 / 0.28 / 0.28 MB (no growth with K) |
| 7. 10 forks staggered by 100k parent writes (idle) | 262.38 | 262.38 | 0 |
| 7. then each derivative writes 10k | 274.10 | 290.48 | **16.37 MB** |
| 8. derivatives deleted one by one | 257.14 → 104.93 | 271.91 → 104.93 | 14.77 → 1.77 → 0 |
| 9. all branches deleted | 0 | 0 | 0 |

After every derivative deletion, origin live bytes equal ctl live bytes. "Allocated" and "freed"
totals per step are in the raw `R mem` records (`alloc_total`, `freed_total`).

## 4. Write path (1M keys, ns/op median over 5 processes per binary; counts per engine)

`prod/ctl` measures noise between identical engine code. `counts` = allocations, bytes and
in-place share per op.

### SET (update)

| Arm | Window | ctl | origin | origin/ctl | prod/ctl | Counts ctl → origin |
|---|---|---:|---:|---:|---:|---|
| base | 0-1k / 1k-10k / … / 300k-1M | 224-234 | 225-231 | 0.971-1.028 | 0.943-0.983 | identical |
| fork | 0-1k | 401 | 420 | 1.048 | 1.032 | identical |
| fork | 10k-30k / 30k-100k / 300k-1M | 302 / 257 / 237 | 312 / 265 / 228 | 1.036 / 1.034 / 0.962 | | identical |
| forkmain | 0-1k … 300k-1M | | | 1.002-1.049 | 0.964-0.975 | identical |
| drop (parent deleted at 10k) | 10k-30k | 230 | 303 | **1.315** | 0.991 | in place 100% → 20%, 1.00 → 2.16 allocs |
| drop | 30k-100k / 100k-300k | 224 / 225 | 250 / 217 | 1.114 / 0.964 | | 100 → 41% / 100 → 62% |
| parentrw (parent rewrote all, then the fork writes) | 0-1k / 1k-10k / 10k-30k / 30k-100k | 418 / 339 / 291 / 257 | 655 / 417 / 375 / 279 | **1.566** / 1.230 / 1.286 / 1.087 | | 100% → 0.6 / 6.6 / 20 / 41% |
| **childrw** (the fork rewrote all, then the parent writes) | 0-1k / 1k-10k / 10k-30k / 30k-100k / 100k+ | 404 / 332 / 304 / 264 / 252 | 652 / 382 / 372 / 297 / 254 | **1.613** / 1.148 / 1.223 / 1.121 / 1.008 | | as parentrw |
| snaps (10 snapshots, each writes 1k) | all | | | 0.982-1.092 | | +2-7% allocs and bytes |

### DEL

| Arm | Window | ctl | origin | origin/ctl | prod/ctl | Counts |
|---|---|---:|---:|---:|---:|---|
| base | 0-1k | 217.8 | 231.2 | **1.062** | 1.028 | identical |
| base | 1k-300k | | | 0.981-1.009 | 0.958-1.015 | identical |
| base repeat (5 more processes) | 0-1k / later | 239.0 / … | 254.8 / … | **1.066** / 0.954-1.023 | 1.021 / 0.942-1.023 | identical |
| fork, forkmain | all | | | 0.930-1.037 | 0.940-1.088 | identical |
| drop | 10k-30k / 30k-100k / 100k-300k | 215 / 218 / 214 | 254 / 198 / 170 | 1.185 / 0.907 / 0.795 | | 100% → 19 / 38 / 55% |
| parentrw | 0-1k / 1k-10k / 10k-30k / later | 438 / 330 / 277 / 251-228 | 664 / 380 / 305 / 214-170 | 1.515 / 1.153 / 1.100 / 0.852-0.746 | | |
| childrw | 0-1k / 10k-30k / later | 415 / 293 / 261-238 | 644 / 310 / 230-191 | 1.551 / 1.057 / 0.882-0.805 | | |
| snaps | all | | | 1.009-1.060 | | +4-6% allocs |

In the drop / parentrw / childrw arms the origin engine's counts equal those of the `fork` arm
window for window (for example, update 10k-30k: 2.163 allocs, 200.1 B, 20.0% in place). The
derivative, or the parent, stays on the post-fork curve instead of returning to in-place writes.

Late-window DEL in the path-copying arms is *faster* than in-place DEL (0.75-0.91x). The `fork` arm
shows the same against `base` in this run: 170-182 vs 222-227 ns at 100k-300k. This is unexplained;
a hypothesis is the better locality of freshly copied tables.

### BRANCH + DELBRANCH pair, 1M keys, 100k pairs, median of 3 processes

| prod | ctl | origin |
|---:|---:|---:|
| 28.5 ns | 33.0 ns | 32.6 ns |
