# Phase 7 benchmark plan: branch net changes (derivative DIFF)

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Design only: nothing here has been built or run. Companion to
[`BRANCH_NET_DIFF_RESEARCH.md`](BRANCH_NET_DIFF_RESEARCH.md). It replaces the workload list of
[`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md) for the derivative semantics, and reuses that
plan's methodology (sections 3, 5 and 6 there).

The plan covers two things: what a DIFF costs, and what keeping `origin_root` costs.

## 1. Questions

1. Does `DIFF exp` cost what the model predicts: proportional to the derivative's written paths,
   independent of tree size and of the parent's activity?
2. How much faster is it than a naive full-state comparison, as a function of k/n?
3. What do the "no net change" histories cost (SET-back, insert+delete, delete+reinsert, identical
   rewrites)?
4. How much memory does `origin_root` pin, and is it exactly the predicted amount?
5. Does `origin_root` change the cost of normal writes? Where it should not change anything (parent
   alive), is the difference zero? Where it should (parent deleted, parent writing on rewritten
   paths), how large is it?
6. How do LIMIT and the early stop bound the work for `DIFF main` and other huge results?

## 2. Harness (isolated from production)

* `bench/profile/harness/make_experiment_netdiff.py` generates two git-ignored copies in
  `bench/build/profile/`. In `trie_index_netdiff.zig`, production is copied verbatim and `diffExp`
  is appended with comptime variants `b0` (pointer skipping), `b1` (no table skipping) and `b2` (no
  pointer equality); there is also a count copy with visit counters. In `engine_netdiff.zig`,
  `Engine` is copied with a comptime `origin: bool`. When it is false, the copy is production
  verbatim, which is the control arm. When it is true, `Branch.origin` is added, with a second
  retain at fork, a second release at delete and in `deinit`, origins in `collectRoots`, and
  `diff(name)`.
* `bench/profile/harness/netdiff_profile.zig` links the generated engine (`-Mengine=…`), as the
  6.3/6.4 harnesses do. `bench/profile/netdiff_bench.sh`, `summarize_netdiff.py`, results in
  `bench/profile/results/netdiff/<run>/`.
* Before any timing, a self-test mode runs 4.1-4.5 below at small n with all five test hash
  configurations. Its expected-change oracle is the harness's own record of the fork-point map and
  the current map.

## 3. Fixed parameters

As [`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md) section 3:
* n = 1M primary and 100k for k/n scaling, with 16 B / 64 B entries;
* random insertion order;
* k ∈ {10, 100, 1k, 10k, 100k}, plus 300k and all n for high divergence;
* ReleaseFast, Zig 0.17.1, libc malloc, Apple A18 Pro;
* ≥ 5 processes × ≥ 15 timed calls per cell, with rotated arm order and identical-copy control arms
  (L87).

## 4. Scenarios

`main` holds the base; `BRANCH exp`; `exp` is written unless stated.

### 4.1 Large branch, small divergence

| Id | Workload | Expected |
|---|---|---|
| S0 | no writes after fork | 0 changes; `origin.node == current.node`, O(1) |
| S1 | k ∈ {10, 100, 1k} updates with new values (uniform; and Zipf 0.99, recording distinct d) | k (d) updated |
| S2 | k inserts; k deletes; k mixed (50% update, 25% insert, 25% delete) | as applied |

### 4.2 Moderate divergence

| Id | Workload | Expected |
|---|---|---|
| M1 | S1/S2 at k ∈ {10k, 100k} | as applied |
| M2 | M1 with the parent also writing k disjoint keys after the fork (0, k, 10k) | **the same DIFF output and cost as M1** (one-sided property) |

### 4.3 High divergence

| Id | Workload | Expected |
|---|---|---|
| H1 | 300k distinct updates; 1M uniform writes (≈ 632k distinct); every key rewritten | as applied |
| H2 | delete every key | n removed; `current.node == null` |
| H3 | `DIFF main` (empty origin) with LIMIT 100 / 10k / none | n added; early stop: time ∝ limit, not n |

### 4.4 No net changes

| Id | Workload | Expected |
|---|---|---|
| Z1 | SET k keys to their current value | 0 changes |
| Z2 | SET k keys to new values, then back to the originals | 0 |
| Z3 | insert k new keys, then delete them | 0 |
| Z4 | delete k keys, then reinsert their original values | 0 |
| Z5 | Z1-Z4 with large values (1 KiB, 16 KiB) | 0; measures the value-compare cost |

For each, record the cost against S1/M1 at the same k. Expected: about equal. This quantifies the
"writes, not net changes" limitation.

### 4.5 Collision-heavy

| Id | Workload | Expected |
|---|---|---|
| C1 | the 12-bit and 3-bit truncated hashes of the ownership tests at n = 100k; S1 at k = 100 | as applied; deep chains, many buckets |
| C2 | collide-all hash at n ∈ {100, 1,000}: one bucket; change 1 key, delete 1, delete + reinsert 1 | as applied; bucket order changes in the last case |
| C3 | adversarial bucket of b ∈ {2, 16, 128, 1024} under a 1M-key tree; one key changed | 1 updated; growth ∝ b² expected |

### 4.6 Retention and lifecycle (engine A/B: `origin = false` vs `true`)

| Id | Workload | Expected with origin |
|---|---|---|
| R1 | `exp` writes w ∈ {10k, 100k, 1M}; `main` alive and untouched | Δ live identical to control (**0 extra bytes**) |
| R2 | as R1, then `main` deleted (engine level) | control frees 2.81 / 15.7 / 70.4 MB (measured analogue); origin arm frees **0**; live bytes exactly equal to the control's before the deletion |
| R3 | `main` writes w disjoint keys while `exp` lives | origin pins main's superseded part: extra = control's bytes freed by deleting the untouched `exp`, within 0 bytes |
| R4 | DISCARD: delete `exp` after R1/R2/R3 | everything `exp` and its origin exclusively held is freed; live bytes = a fresh build of the survivors (`back_to_base`) |
| R5 | chain: `a` from `main`, `b` from `a`; delete `a`; DIFF `b`; delete `b` | `b`'s DIFF unchanged by `a`'s deletion; exact reclamation |

Allocation and byte counts are deterministic, so R1-R5 are **exact equality** checks, not
statistical ones.

### 4.7 Impact on normal writes (engine A/B)

| Id | Workload | Expected |
|---|---|---|
| W1 | `exp` writes 1M (uniform, Zipf) with `main` alive: the `fork` arm of `branch_profile` | identical code paths, so equal within noise; same in-place share per window |
| W2 | `main` writes with `exp` alive and untouched (`forkmain` arm) | equal within noise |
| W3 | `drop` arm: `main` deleted at 10k writes, `exp` keeps writing | control returns to about 100% in place; origin arm follows the `fork` curve (post-6.3b: 232 vs 137 ns at 10k-30k, 179 vs 139 at 30k-100k, about equal after 100k) |
| W4 | `exp` rewrites k paths, then `main` writes the same keys | origin arm: one extra path copy per shared table; quantify |
| W5 | `BRANCH` and `DELBRANCH` time, undiverged and diverged | +1 retain / +1 release; DELBRANCH pause includes the origin's exclusive part |

## 5. Measurements

* **DIFF:** time per call (median, p10/p90, IQR across processes); table pairs, slot compares,
  entries dereferenced, value bytes compared, bucket compares (count copy); allocations during the
  DIFF (must be 0); `physicalDigest` of both roots, `Stats` and `checkRefcounts` unchanged;
  emitted changes equal to the oracle (checked on every timed call, outside the timed region).
* **Retention:** `Stats.liveBytes`, `census` of all roots including origins, malloc live bytes.
* **Writes:** ns per write per window, allocations, bytes, in-place share, as `branch_profile`.
* **Server (after 7b):** reply bytes, end-to-end latency, retained reply capacity (L93), p99 GET
  latency of a concurrent client while `DIFF main` runs with and without LIMIT.

## 6. Baselines

* **B2 (naive full-state comparison, aligned):** byte-compare every entry of both trees. This is the
  cost of a DIFF that cannot use sharing.
* **B3 (lookup-based):** enumerate the origin and `get` each key in current; enumerate current and
  `get` in the origin.
* **B1:** aligned walk without table skipping. It isolates the value of shared tables from that of
  shared entries.
* **References:** one read-only full walk; `release` of the same divergence (BRANCH_REPORT
  section 5).
* **Model predictions:** `bench/profile/model_diff.py` (table in the research report, section 3.2).

## 7. Artifacts to avoid

As [`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md) section 6: warm vs cold (cold primary),
random insertion and mutation order, process-level modes with control arms, a checksum against dead
code, encoding timed separately, a correctness check on every timed run. Two additions:

* in the W arms, both engine copies are generated by the same script. The `origin = false` copy must
  be byte-identical to production, checked with `cmp`, so an A/B difference cannot come from code
  generation of unrelated changes;
* in the R arms, the memory pass and the time pass are separate runs, as in `branch_profile`.

## 8. Pre-registered criteria

**Validated** if:

* N1: S0 takes ≤ 1 µs, independent of n;
* N2: B0 time over S1/S2/M1 fits `ns = a + b·pairs + c·entries` with R² ≥ 0.9, and the count copy
  reproduces the model's pair and slot counts within a few percent;
* N3: B2 / B0 ≥ 100x at k ≤ 0.1% of n and ≥ 10x at k ≤ 1% of n (1M keys, cold);
* N4: M2 cost equals M1 within noise (independence from parent writes);
* N5: Z1-Z4 return 0 changes in every run, and cost within 2x of S1/M1 at equal k;
* N6: R1 extra bytes = 0 exactly, and R2-R5 match their predictions exactly;
* N7: W1 and W2 are equal within the control arms' noise floor;
* N8: H3 with LIMIT stops after n + 1 changes, with time ∝ limit.

**Invalidated / needs redesign** if:
* N2 or N3 fails. The structural advantage would then be overstated, and the cause must be found
  first.
* N6 fails. Then the retention model is wrong, which is a correctness concern for reclamation.
* N7 fails. The origin would then cost something on the write path, and that would have to be
  explained before 7b.

**Characterized, not pass/fail:** the W3 and W4 penalties; the k/n crossover where B2 / B0 < 2;
C3's growth with b; Z5's cost per value byte; the absolute full-walk time for `DIFF main` without
LIMIT, against the L35 pause scale (~50 ms).

## 9. Output

`bench/profile/reports/NETDIFF_REPORT.md` with tables per scenario, model vs measured, criteria
verdicts, raw records in `bench/profile/results/netdiff/`, and new or changed `LIMITATIONS.md`
entries.
