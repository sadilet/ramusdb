# Phase 7 benchmark plan: branch DIFF

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Design only: nothing here has been built or run. Companion to [`DIFF_RESEARCH.md`](DIFF_RESEARCH.md),
which defines the algorithm (B0) and the baselines (B1-B3). The plan follows the methodology of
`bench/profile/` (in-process harness, generated copies of `trie_index.zig`, rotated arms, raw `R`
records plus a summarizer).

## 1. Questions the benchmark must answer

1. Does B0's time follow the physically divergent structure (table pairs and entries visited) rather
   than the tree size? This tests the structural-sharing claim.
2. How large is the advantage over a full comparison (B2) and over a lookup-based diff (B3), as a
   function of k / n, and where is the crossover?
3. Does table-level skipping matter beyond entry-level skipping (B0 vs B1)?
4. What do no-op rewrites, churn and unrelated histories cost? These are the "writes, not changes"
   limitation.
5. What are the absolute worst-case times under the global mutex? They set the default `LIMIT` and
   size the pause.
6. Server level: reply size, end-to-end latency, and the effect on other clients.

## 2. Harness

* `bench/profile/harness/make_experiment_diff.py` generates `trie_index_diff_{count,time}.zig` in
  the git-ignored `bench/build/profile/`. Each is production verbatim plus an appended `diffExp`
  with a comptime `variant: enum { b0, b1, b2 }`, so the three arms share every line except their
  skip tests. The count copy adds counters for pairs visited, slots compared, entries dereferenced,
  value bytes compared, subtree enumerations and bucket compares. B3 uses the production `get` plus
  an enumeration helper in the same copy.
* `bench/profile/harness/diff_profile.zig` links the copy, not the production module: before 7a there
  is no production `diff`. After 7a, a `prod` arm times the production function and must match `b0`
  within noise, as the `prod_solo` arm did in 6.4b.
* `bench/profile/diff_bench.sh` (build/run/ab, as `del_cow_bench.sh`) and
  `bench/profile/summarize_diff.py`. Results go to `bench/profile/results/diff/<run>/`.
* The callback counts kinds and folds a checksum of key bytes, printed at the end. This keeps the
  walk from being optimized away and keeps output encoding out of the algorithm timing.

## 3. Fixed parameters

| Parameter | Value |
|---|---|
| Base sizes n | 1,000,000 (primary), 100,000 (k/n scaling); 10M optional if memory allows |
| Entries | 16 B keys / 64 B values (the `rbench` small profile, as all harnesses); value sweep in D13 |
| Base build | keys inserted in a seeded random order, so allocation addresses do not follow hash order |
| k (distinct keys) | 10, 100, 1,000, 10,000, 100,000; plus 300,000 and all n in D9 |
| Build | ReleaseFast, Zig 0.17.1, libc malloc, as the earlier reports |
| Repetitions | ≥ 5 processes × ≥ 15 timed DIFFs per cell; arm order rotated per process (`rot_compare.py` pattern) |
| Seeds | fixed and recorded per cell (key permutation, mutation choice, Zipf draw) |

## 4. Workloads

`main` holds the base, `exp = BRANCH main`, and only `exp` is written unless stated. Each workload
produces an exact expected change set, computed by the harness from its own record of writes.

| Id | Workload | Expected output |
|---|---|---|
| D0 | identical: fork, no writes; also DIFF of a branch with itself | 0 changes, O(1) |
| D1 | update k distinct existing keys with new values, uniform | k changed |
| D2 | Zipf 0.99 updates: w writes for w ∈ {10 … 100k}; record distinct d | d changed |
| D3 | insert k new keys | k added |
| D4 | delete k existing keys | k removed |
| D5 | k mixed ops on distinct keys: 50% update, 25% insert, 25% delete | as applied |
| D6 | no-op rewrite: SET k existing keys to their current value | 0 changes |
| D7 | churn: insert k new keys, then delete them | 0 changes |
| D8 | two-sided: `main` and `exp` each get k disjoint updates (a); overlapping keys set to the same value on both (b) and to different values (c) | 2k / 0 / k changed |
| D9 | high divergence: 300k distinct updates; 1M uniform writes (≈ 632k distinct); every key rewritten | as applied |
| D10 | unrelated histories: from an empty fork, two branches loaded with the same n pairs in different orders (no sharing); variant with 1% of values different | 0 / 1% changed; also assert equal `shapeDigest` |
| D11 | empty: DIFF(empty, main), DIFF(main, empty), DIFF(empty, empty) | n added / n removed / 0 |
| D12 | collisions: the 12-bit and 3-bit test hashes at n = 100k with D1 at k = 100; adversarial bucket of b ∈ {2, 16, 128, 1024} keys with one key changed | as applied |
| D13 | value size: D1 at k ∈ {1k, 10k} and D6 at k = 10k, values 64 B / 1 KiB / 16 KiB | as D1 / D6 |

## 5. Measurements

Per cell and arm:

* **Time**: ns per DIFF, median with p10/p90 and IQR across processes. D0 is measured in batches of
  10⁵ DIFFs because one call is below timer resolution.
* **Counts** (count copy, separate run): table pairs, slot compares, entries dereferenced, value
  bytes compared, enumerated subtree entries, bucket compares, changes by kind.
* **Invariants**, checked outside the timed region on every timed DIFF: emitted changes equal the
  expected set; zero allocations during the DIFF (counting allocator); `physicalDigest` of both
  roots, `Stats` and `checkRefcounts` unchanged.
* **Context**: `census` of the two roots before the DIFF (shared vs unique tables). Ties time to
  structure.
* **Reference times**: one read-only full walk of one tree; DELBRANCH of the same divergence (the
  `release` anchor from BRANCH_REPORT section 5).

Server level (after 7b, `server_bench.py` style): reply bytes; end-to-end DIFF latency over TCP;
peak RSS and the connection's retained reply capacity (L93); p50/p99 latency of a concurrent GET
client while DIFF runs (the lock-hold cost, L40/L59), for D1 at k = 10k, D9 and D11.

## 6. Avoiding artifacts

* **Cache warmth.** A DIFF right after the mutations finds their paths in cache. Report a *warm* case
  (immediately after) and a *cold* case (after streaming a 256 MiB buffer); the cold case is primary.
* **Address locality.** Random insertion order for the base, random mutation order; never build both
  sides in one hash-ordered pass.
* **Process-level modes (L87).** Multiple processes per cell, rotated arm order, and identical-copy
  control arms (two `b0` copies) to measure the noise floor, as in 6.4b.
* **Dead-code elimination.** Checksum output; the counting callback is not inlined away.
* **Encoding cost.** The algorithm is timed with the counting callback; RESP encoding is measured
  separately at server level.
* **Correctness masking speed.** Every timed run is checked against the expected set. A fast wrong
  arm is rejected, not reported.
* **Machine.** Idle machine, same hardware as earlier reports (Apple A18 Pro); record CPU, OS, commit.

## 7. Model predictions to test against

From `python3 bench/profile/model_diff.py 1000000 1` (one side written, uniform; objects = tables
and entries read on both sides):

| k | pairs | slot compares | objects | B2 / B0 (objects) |
|---:|---:|---:|---:|---:|
| 10 | 36 | 841 | 92 | 28,437x |
| 100 | 293 | 6,149 | 786 | 3,329x |
| 1,000 | 2,328 | 43,407 | 6,656 | 393x |
| 10,000 | 16,145 | 221,442 | 52,290 | 50x |
| 100,000 | 91,978 | 795,802 | 383,956 | 6.8x |

At n = 100k: 49x at k = 1,000 and 6.6x at k = 10,000. The count copy must reproduce the pair and slot
counts within a few percent for D1/D3; a larger gap means the model or the implementation is wrong.

## 8. Pre-registered criteria

The structural-sharing advantage is **validated** if all of these hold:

* **V1**: D0 takes constant time, independent of n (≤ 1 µs).
* **V2**: across D1-D5 cells, `ns = a + b·pairs + c·entries` fits B0 with R² ≥ 0.9. Time follows the
  divergent structure, as `ns = 146 + 3.4·slots` did for COW writes.
* **V3**: B2 / B0 ≥ 100x at k ≤ 0.1% of n and ≥ 10x at k ≤ 1% of n (1M keys, cold).
* **V4**: B1 / B0 ≥ 5x at k ≤ 1% of n. Table skipping matters, not only entry skipping.

It is **invalidated or overstated** if V2 fails (time does not follow structure) or V3 fails at
k ≤ 1% of n. In that case the report's model is wrong, and the reason (memory latency, enumeration,
callback overhead) must be found before any API work.

**Characterized**, not pass/fail:

* the crossover k / n where B2 / B0 < 2;
* D6/D7 cost against D1 at equal k. Expected equal: it quantifies "writes, not changes";
* D10 and D11 absolute times at 1M keys. If above ~50 ms (the L35 pause scale), the default `LIMIT`
  alone does not bound the pause, because the count pass still walks everything. That would need a
  documented pause or a different design;
* D12 bucket growth, expected ∝ b²;
* D13 cost per value byte in no-op rewrites.

## 9. Output

A report `bench/profile/reports/DIFF_REPORT.md` with per-workload tables (time, counts, ratios
against B1/B2/B3, model prediction), the fit, the criteria verdicts, raw records under
`bench/profile/results/diff/`, and new or changed `LIMITATIONS.md` entries.
