# Phase 7 architecture study: benchmark results (origin root A vs net-change ledger B / B′)

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Prototype measurements on generated copies, **not production**. Plan and pre-registered criteria:
[`BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md). Analysis:
[`BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md`](BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md).

**Engines:**
* **prod:** `src/engine`.
* **ctl:** generated verbatim copy.
* **A (origin):** the Phase 7a origin-root tree, unchanged.
* **B (ledger):** net-change ledger on `std.StringHashMapUnmanaged`.
* **B′ (ledgerarr):** the same ledger on `std.StringArrayHashMapUnmanaged` (swap-remove, no
  tombstones). Its only code difference is three container calls. It was added **after** the main
  suite exposed a tombstone pathology in B (section 4) and measured in a second run.

**Setup:** Apple A18 Pro, 8 GiB, Zig 0.17.1, ReleaseFast (selftests ReleaseSafe), libc malloc, 16 B
keys / 64 B values, 1M keys unless stated. Load average 1.8-2.7 (not idle). Commit `dc0f5e8` plus
uncommitted experiment files.

**Raw data:**
* main suite: [`bench/profile/results/archstudy/run1/`](../../bench/profile/results/archstudy/run1/)
  (`summary.md`);
* B′ run: [`run1/variant_arr/`](../../bench/profile/results/archstudy/run1/variant_arr/), with ctl
  and B re-run in the same session;
* reproduce: `bench/profile/archstudy_bench.sh build && … all <dir>`;
  `bench/profile/archstudy_variant.sh <dir>`; `python3 bench/profile/summarize_archstudy.py <dir>`.

## 1. Correctness and atomicity

| Check | A (origin) | B (ledger) | B′ (ledgerarr) |
|---|---|---|---|
| Directed cases, 5 hash configs (incl. collide-all) | pass | pass | pass |
| Fuzz (300 seeds × 3,000 ops): DIFFs equal to the oracle | 260,365 / 260,365 | 277,106 / 277,106 | 278,799 / 278,799 |
| LIMIT checks | 260,365 exact | 277,106 exact | 278,799 exact |
| Engine calls armed with an allocation failure | 90,622 | 90,138 | 90,391 |
| Injected failures that surfaced, each verified unchanged + full check | 33,021 | 35,911 | 35,880 |
| Swallowed failures | 0 | 0 | 0 |
| Allocation sweep (10 seeds × 60 ops, every index, single + sticky) | 3,706 runs pass | 3,418 runs pass | 3,414 runs pass |
| Sweep scripts: index allocations / ledger allocations | 3,570 / 0 | 3,126 / 156 | 3,126 / 152 |
| B pins only entries (`exact`) in every check and every memory record | n/a | yes | yes |
| Ledger mutation survey (12 defects) | n/a | **12 / 12** | **12 / 12** |

The mutation survey ran during harness validation, before the plan was written. It first showed
11 / 12: a leaked ledger key copy went undetected. The prototype engine then gained a teardown leak
check for ledger bytes, and the survey caught 12 / 12. Mutants caught include:
* removing a record not dropped on revert;
* a baseline not retained;
* a baseline read after the write;
* each `errdefer` undo removed;
* the capacity reservation moved after the HAMT write: caught as "state changed by a failed call",
  the atomicity hazard;
* ledger memory not freed on branch deletion;
* LIMIT off by one.

## 2. Write path: SET (ns/op, median over 5 processes per engine; X/ctl)

From the main suite. Every engine ran in the same session, interleaved.

| Arm | Window | ctl | A/ctl | B/ctl | In-place % ctl / A / B | B index counts = ctl |
|---|---|---:|---:|---:|---|---|
| base (`main`, no fork) | all 6 | 207-217 | 1.022-1.038 | 1.011-1.096 | 100 / 100 / 100 | yes |
| fork (write the fork, parent alive) | 0-1k / 10k-30k / 100k-300k / 300k-1M | 404 / 299 / 218 / 217 | 1.00 / 1.01 / 1.01 / 1.00 | **1.46 / 1.53 / 1.68 / 1.54** | equal | yes |
| forkmain (write the parent) | all | 213-402 | 0.98-1.03 | 0.99-1.03 | equal | yes |
| drop (parent deleted at 10k) | 10k-30k / 30k-100k / 300k-1M | 224 / 217 / 210 | **1.32** / 1.15 / 1.02 | 1.29 / 1.27 / **1.53** | 100 / 20 / 100 → 100 / 85 / 100 | yes |
| parentrw (the parent rewrote all) | 0-1k / 10k-30k / 300k-1M | 415 / 288 / 209 | **1.56** / 1.25 / 1.05 | 1.08 / 1.19 / **1.51** | 100 / 0.6 / 100 … | yes |
| childrw (the fork rewrote all; the parent writes) | 0-1k / 10k-30k / 300k-1M | 416 / 289 / 206 | **1.59** / 1.27 / 1.11 | **0.90** / 0.91 / 0.98 | 100 / 0.6 / 100 … | yes |
| snaps | all | 216-353 | 1.01-1.07 | 0.99-1.02 | A lower | yes |
| fresh (each key once) | 0-1k / 100k-300k / 300k-1M | 375 / 206 / 195 | 1.18 / 1.01 / 1.00 | **1.63 / 1.69 / 1.79** | equal | yes |
| repeat (1k hot keys) | 10k-30k / 300k-1M | 97 / 113 | 1.02 / 1.04 | 1.21 / 1.13 | equal | yes |
| revert (SET new, SET back) | 0-1k / 30k-100k / 300k-1M | 219 / 174 / 148 | 1.02 / 1.05 / 1.03 | **1.56 / 2.72 / 19.6** | equal | yes |

### DEL (5 windows to 300k deletes)

| Arm | A/ctl | B/ctl | Notes |
|---|---|---|---|
| base | 0.97-1.02 | 0.99-1.04 | counts identical |
| fork | 0.89-0.95 | **1.20-1.76** | |
| forkmain | 0.89-0.96 | 0.87-0.94 | |
| drop | 0.77-1.09 | 1.14-1.41 | A loses recovery (in place 19-55%), B keeps it |
| parentrw | 0.77-1.45 | 1.04-1.41 | |
| childrw | 0.80-1.51 | **0.78-0.83** | B faster than ctl |
| delre (DEL, reinsert the original) | 0.92-1.00 | **1.36-10.0** | tombstones, section 4 |

* **Index counts** (allocations, bytes, in-place share) of B equal ctl in **every** window of every
  arm, SET and DEL. A's differ exactly where the origin keeps the fork version shared.
* **B faster than ctl in childrw.** The ledger still holds the parent's superseded entries (they are
  the child's baselines), so the parent's overwrite only decrements a refcount instead of freeing.
  The free is deferred to branch deletion.
* **Late-window DEL is faster for path-copying arms** (A drop / parentrw, as in 7a). Unexplained,
  same as 7a.

### Per-op latency (SET, p50 / p99 / p99.9 ns, median of 3 processes; quantum ~41 ns)

| Arm, window | ctl | A | B | B′ |
|---|---|---|---|---|
| base 100k-300k | 208 / 459 / 1333 | 208 / 459 / 1375 | 208 / 417 / 1291 | — |
| fork 0-1k | 334 / 1458 / 3250 | 334 / 1667 / 5875 | 459 / 2291 / **15417** | 500 / 2250 / 8000 |
| fork 100k-300k | 208 / 459 / 1291 | 209 / 500 / 1250 | 292 / 708 / 1542 | 292 / 750 / 1875 |
| childrw 0-1k | 416 / 791 / 1709 | 625 / 1584 / 2333 | 375 / 750 / 1333 | — |
| revert 100k-300k | 125 / 458 / 917 | 125 / 458 / 791 | 208 / **12791 / 15667** | 167 / 625 / 792 |

DEL `delre` 100k-300k: ctl 125 / 459 / 1208; B 209 / **16375 / 17709**; B′ 208 / 583 / 1333. (B′
latencies come from the second run, against a same-session ctl.)

## 3. DIFF (cold: 256 MiB evicted before each call; median of 7, 10M: 3)

| n | Scenario | Net changes | A b0 | A b2 (naive) | B lg | B′ lg | B lgg (classify by lookup) |
|---:|---|---:|---:|---:|---:|---:|---:|
| 1M | untouched | 0 | 333 ns | 30.8 ms | 375 ns | 42 ns | 250 ns |
| 1M | 0.1% updated | 1,000 | 329 µs | 31.0 ms | 18.6 µs | 12.2 µs | 102 µs |
| 1M | 1% updated | 10,000 | 2.21 ms | 31.5 ms | 137 µs | 88 µs | 980 µs |
| 1M | 10% updated | 100,000 | 12.0 ms | 35.3 ms | 1.37 ms | 948 µs | 14.2 ms |
| 1M | 100% updated | 1,000,000 | 59.7 ms | 58.6 ms | 15.0 ms | 6.71 ms | 134 ms |
| 1M | 100% deleted | 1,000,000 | 15.0 ms | 14.8 ms | 13.6 ms | 7.73 ms | 15.7 ms |
| 1M | 1% mixed | 10,000 | 2.09 ms | 31.4 ms | 115 µs | 69 µs | 912 µs |
| 1M | 1% + parent writes 1% | 10,000 | 2.21 ms | 31.2 ms | 130 µs | 88 µs | 889 µs |
| 1M | **cancelled**: 1% same-value rewrites | 0 | 2.35 ms | 31.2 ms | 208 ns | 41 ns | 292 ns |
| 1M | cancelled: 1% SET then back | 0 | 2.37 ms | 31.1 ms | 125 ns | 42 ns | 334 ns |
| 1M | cancelled: 1% insert then delete | 0 | 1.27 ms | 30.9 ms | 375 ns | 41 ns | 42 ns |
| 1M | cancelled: 1% delete then reinsert | 0 | 2.32 ms | 31.2 ms | 292 ns | 42 ns | 250 ns |
| 1M | cancelled: 1% × 5 SETs then back | 0 | 2.30 ms | 31.2 ms | 292 ns | 42 ns | 334 ns |
| 100k | 1% updated | 1,000 | 181 µs | 2.93 ms | 13.9 µs | 11.7 µs | 63.8 µs |
| 100k | 100% updated | 100,000 | 5.03 ms | 4.89 ms | 1.14 ms | 720 µs | 15.6 ms |
| 10M | untouched | 0 | 542 ns | 324 ms | 250 ns | 250 ns | 542 ns |
| 10M | 0.1% updated | 10,000 | 4.58 ms | 323 ms | 208 µs | 126 µs | 1.24 ms |
| 10M | 1% updated | 100,000 | 27.9 ms | 328 ms | 1.49 ms | 1.03 ms | 15.9 ms |
| 10M | 10% updated | 1,000,000 | 149 ms | 368 ms | 15.8 ms | 6.86 ms | 210 ms |
| 10M | cancelled: 1% same-value rewrites | 0 | 28.7 ms | 328 ms | 84 ns | 42 ns | 458 ns |
| 10M | cancelled: 1% SET then back | 0 | 29.1 ms | 330 ms | 42 ns | 333 ns | 583 ns |

**LIMIT, cold:**

| LIMIT | A | B | B′ |
|---:|---:|---:|---:|
| 100 | 6.3-26.8 µs | 2.0-2.8 µs | 1.5-2.8 µs |
| 10,000 | 0.41-1.46 ms | 89-214 µs | 91-156 µs |

**Measurement caveats:**
* "Untouched" includes the branch-map lookup after eviction (a few hundred ns cold), so it reads
  higher than 7a's 42 ns.
* Single sub-µs cold readings are at the timer quantum.
* B's "records" in the `upd1par` rows count both ledgers (`p` is also a derivative).

## 4. B's churn pathology and the B′ fix

In B, a revert (insert a record, then remove it) leaves an open-addressing tombstone in
`std.HashMap`. Removal restores `available`, so the map never rehashes, and lookups of absent keys
probe ever longer.
* **Measured:** revert reaches 19.6x ctl and delete+reinsert 10x, with p99 12.8-16.4 µs.
* **B′** (array hash map, swap-remove), second run, same-session ctl:
  * revert 1.37-1.48x (B in the same run: 1.49-19.6x);
  * delete+reinsert 1.21-1.32x (B: 1.41-10.0x);
  * latency tails normal.
* **The first-touch overhead is unchanged:**
  * fork: B′ 1.45-1.61x (B 1.47-1.70x);
  * fresh: B′ 1.45-1.52x (B 1.49-1.80x);
  * DEL fork: B′ 1.29-1.57x (B 1.34-1.85x).
* **B′ index counts equal ctl** in every window.
* **B′ base arm:** within tolerance in 5 of 6 windows, one at 1.165 (300k-1M, counts identical).

**[H] The first-touch overhead** (about +100-155 ns per first write of a key) grows with ledger size
(1.47x → 1.80x as the ledger reaches hundreds of thousands of records), while repeat writes to hot
keys cost only +10-25 ns. That is consistent with a cache miss on a multi-MB map insert plus the
extra baseline lookup. It was not decomposed.

## 5. Memory (1M-key tree = 104.93 MB index; bytes exact)

"Pinned" = index bytes no current root reaches. "Ledger" = map storage + owned key copies.
"Extra" = pinned + ledger.

| Scenario | Step | A pinned | B pinned | B ledger | B extra | B′ ledger | B′ extra |
|---|---|---:|---:|---:|---:|---:|---:|
| fork, no mutation | forked | 0 | 0 | 0 | 0 | 0 | 0 |
| child changes 1k keys (parent idle) | | 0 | 0 | 0.07 | 0.07 | 0.05 | 0.05 |
| child changes 10k | | 0 | 0 | 0.54 | 0.54 | 0.57 | 0.57 |
| child changes 100k | | 0 | 0 | 4.33 | 4.33 | 7.07 | 7.07 |
| child changes 1M | | 0 | 0 | 69.21 | 69.21 | 54.57 | 54.57 |
| child + parent overwrite the same 10k keys | | 2.83 | 0.92 | 0.54 | 1.46 | 0.57 | 1.49 |
| … same 100k | | 16.29 | 9.20 | 4.33 | 13.53 | 7.07 | 16.27 |
| … same 1M | | 104.93 | 92.00 | 69.21 | **161.21** | 54.57 | 146.57 |
| parent-only writes 100k | | 0 | 0 | 0 | 0 | 0 | 0 |
| child changes 100k, reverts all, then the parent overwrites them | after revert / after parent | 0 / **16.29** | 0 / 0 | 4.33 / 4.33 (0 records) | 4.33 | 7.07 | 7.07 |
| insert+delete churn 100k | | 0 | 0 | 0 | 0 | — | — |
| nested p (100k) → d (100k, half overlapping); p deleted | | 10.79 | 4.60 | 4.33 | 8.93 | 7.07 | 11.67 |
| chain a → b → c (10k each); b deleted / a deleted | | 1.70 / 1.78 | 0.46 / 0.46 | 1.08 / 0.54 | 1.54 / 1.00 | — | — |
| 10 children of one snapshot (10k each), then parent 100k | | 0.28 | 0 | 5.41 | 5.41 | 5.67 | 5.67 |
| 10 staggered snapshots, children rewrite the same 10k | | 18.07 | 0.92 | 5.41 | 6.33 | 5.67 | 6.59 |
| everything deleted | | 0 | 0 | 0 | 0 | 0 | 0 |

* **Ledger structure per record:**
  * B: 67.6 / 54.1 / 43.3 / 69.2 B at 1k / 10k / 100k / 1M records (power-of-two growth);
  * B′: 45.9 / 56.7 / 70.7 / 54.6 B.
* **After a full revert,** records return to 0 but the map keeps its capacity (4.33 MB B, 7.07 MB
  B′) until the branch is deleted.
* **Every row has `exact = 1`** for every engine: B / B′ pin entries only, A's pinned bytes equal
  its census difference, and all live bytes are accounted for.

## 6. Lifecycle (median of 3 processes)

| Measure | ctl | A | B | B′ |
|---|---:|---:|---:|---:|
| `Branch` value size | 32 B | 56 B | 56 B | 72 B |
| BRANCH + DELBRANCH pair | 38 ns | 37 ns | 42 ns | 40 ns |
| delete a child with 1k / 10k / 100k / 1M changes | 0.17 / 1.55 / 12.2 / 48.4 ms | 0.19 / 1.68 / 12.2 / 48.8 ms | 0.19 / 1.64 / 13.2 / **58.8** ms | 0.22 / 1.58 / 14.0 / 57.2 ms |
| nested chain of 10 × 1k writes: build / delete | 4.9 / 2.6 ms | 4.9 / 2.5 ms | **6.4** / 2.6 ms | 6.1 / 2.5 ms |
| 100 branches: fork / delete | 11.6 / 2.5 µs | 18.1 / 2.6 µs | 14.7 / 2.8 µs | 13.2 / 2.8 µs |

In the memory scenarios, deleting a child whose parent overwrote the same keys takes:

| Keys | ctl | A | B |
|---:|---:|---:|---:|
| 100k | 12.9 ms | **26.2 ms** | 17.1 ms |
| 1M | 49.5 ms | **115 ms** | 92 ms |

A releases the pinned paths; B releases the baseline entries.
