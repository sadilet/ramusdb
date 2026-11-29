# Phase 7 architecture study: benchmark plan (origin root vs net-change ledger)

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Written 2026-11-30 **before** the main suite was run. The harness was validated beforehand: a Debug
selftest, the allocation sweep, and the ledger mutation survey, which ran during harness
validation and found one gap in the harness (fixed: a ledger leak check at teardown). Thresholds are
not to be moved after the results without a recorded reason.

Architectures: **A** = origin root (the Phase 7a prototype, unchanged tree); **B** = per-branch
net-change ledger ([`BRANCH_NET_DIFF_LEDGER_RESEARCH.md`](BRANCH_NET_DIFF_LEDGER_RESEARCH.md)).
Controls: **ctl** = generated verbatim copy of production; **prod** = `src/engine`.

## 1. Harness and engines

* `bench/profile/harness/make_experiment_ledger.py` generates the trees: it reuses
  `make_experiment_netdiff.py` for ctl and origin, and adds `ledger/`.
* `bench/profile/harness/archstudy_profile.zig` is one harness for all engines, so DIFF, memory
  and write measurements use one method.
* `bench/profile/archstudy_bench.sh` builds six binaries and runs the suite:
  * ReleaseFast for prod, ctl, origin and ledger;
  * ReleaseSafe for origin and ledger (the selftest and sweep).
* `bench/profile/harness/ledger_mutants.py`: 12 deliberate ledger defects.
* Same machine and settings as Phase 7a: Apple A18 Pro, 8 GiB, Zig 0.17.1, libc malloc, 16 B keys,
  64 B values, 1M keys unless stated. Arm order is rotated, binaries are interleaved, and there are
  5 processes per binary for write timing.

## 2. Workloads

| Area | Workloads |
|---|---|
| Correctness | Directed cases (5 hash configs × pools 3 / 64 / 1000 + empty-origin cases); fuzz 300 seeds × 3,000 ops, check every 50, 10% of engine calls armed with an allocation failure 0-3 allocations ahead (once or sticky); allocation sweep: 10 seeds × 60-op script, every allocation index failing (single and sticky) |
| Write path, SET | base (no fork), fork (write the fork, parent alive), forkmain (write the parent), drop (parent deleted at 10k), parentrw (the parent rewrote all keys first), childrw (the fork rewrote all keys, then the parent writes), snaps (10 snapshots, each writes 1k), **fresh** (every key written once: first touches), **repeat** (1k hot keys), **revert** (SET new, then SET back to the baseline) |
| Write path, DEL | base, fork, forkmain, drop, parentrw, childrw, snaps, **delre** (DEL, then reinsert the original) |
| Latency | per-op percentiles (p50 / p90 / p99 / p99.9 / max; timer quantum about 41 ns) for SET base, fork, repeat, revert, childrw and DEL base, fork, delre |
| DIFF | n = 100k, 1M (all scenarios) and 10M (subset): untouched, 0.1% / 1% / 10% / 100% updated, 100% deleted, 1% mixed, 1% + parent writes, cancellation (1% same-value rewrites, SET-back, insert+delete, delete+reinsert, 5 SETs then back); LIMIT 100 and 10k; A as b0 / b2, B as `lg` (stored kinds) and `lgg` (classify by lookup) |
| Memory | fork without mutation; the child changes 1k / 10k / 100k / 1M keys (and rewrites them); the same with the parent overwriting the same keys; parent-only writes; revert; insert+delete churn; parent deletion (nested); a nested chain of 3; 10 children of one snapshot; 10 children of staggered snapshots; cleanup |
| Lifecycle | `Branch` value size; BRANCH+DELBRANCH pair; deleting a child with 1k-1M changes; nested chain of 10; 100 branches |

## 3. Measurements

* **Writes:** ns/op per window (batch timing), allocations, bytes and in-place share per op (index
  `Stats`), and ledger bytes.
* **DIFF:** cold (256 MiB evicted) and warm, median of 7 (10M: 3); exact verification against the
  harness's record of touched keys before timing; 0 allocations.
* **Memory, exact:** index live bytes; the census of current roots; pinned = live − census(current).
  For B, the pinned bytes must equal the bytes of the baseline entries no current root reaches
  (`exact=1`), which proves nothing else is pinned. Plus ledger structure bytes (map storage and
  owned key copies, counted by the ledger's allocator wrapper).

## 4. Pre-registered criteria

**Correctness and atomicity (B; A for comparison). All must hold, otherwise B is not viable:**

* **LC1:** 0 oracle mismatches in directed cases and fuzz; 0 ledger invariant violations
  (`ledgerCheck`: every record differs from the current state and has the right kind); record count
  equals the oracle's net-change count in every check.
* **LC2:** every injected allocation failure leaves physical state, live bytes, live allocations,
  root references, branch count and ledger record count unchanged, and passes a full check. No
  injected failure is swallowed.
* **LC3:** the sweep passes for every allocation index, single and sticky.
* **LC4:** B pins only entries (`exact=1` in every check and memory record). DIFF allocates nothing.
  Teardown leaves 0 index bytes and 0 ledger bytes.
* **LC5 (reported):** mutation survey 12 / 12 (it ran before this plan; see the note above).

**Write path (median over processes; tolerance t = max(5%, |prod/ctl − 1|) per window, as in 7a):**

* **LW1, `main` writes (base, forkmain):** B/ctl within t in every window, and index allocations,
  bytes and in-place share identical to ctl.
* **LW2, derivative writes (fork, fresh, repeat, drop, parentrw):** B's index allocations, bytes and
  in-place share identical to ctl in every window (the ledger does not change ownership). Time:
  B/ctl ≤ 1.25 in every window ≥ 10k ops ("material" = above 1.25).
* **LW3, recovery (drop, parentrw, childrw):** B keeps ctl's in-place share, i.e. none of A's lost
  recovery.
* **LW4, revert / delre (record churn):** B/ctl ≤ 1.5.
* **LW5:** BRANCH+DELBRANCH ≤ ctl + 10 ns.

**DIFF:**

* **LD1:** B untouched ≤ 1 µs; B with only cancelled changes (all five cancellation scenarios)
  ≤ 1 µs at every n.
* **LD2:** B at 1% of 1M (10k changes) ≤ A's b0 at the same point (cold).
* **LD3:** LIMIT 100 ≤ 50 µs (both).

**Memory:**

* **LM1:** fork without mutation: B allocates 0 ledger bytes.
* **LM2:** B's pinned bytes ≤ A's pinned bytes in every scenario.
* **LM3:** B's ledger structure cost ≤ 64 B per record amortized (map storage), plus a key copy
  for ADDED keys.
* **LM4:** after cancellation, B has 0 records; after all deletions, 0 bytes.

## 5. Decision framework (pre-registered)

The ten dimensions of the brief are compared from the measured data.

* **B preferred:** LC1-LC4, LW1, LW2 and LD1-LD3 hold, and B is at least as good as A on memory
  (LM2) and recovery (LW3).
* **A preferred:** B fails an LC criterion that cannot be fixed within the design, or materially
  harms writes (LW1 or LW2 fails), while A's measured costs (7a) are acceptable.
* **Neither yet:** both architectures fail essential criteria, or the product question (no
  evidence of need, 7a section 6) dominates.
* In every case the recommendation states the index API and invariant changes each architecture
  requires, because they are part of the cost.
