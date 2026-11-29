# Phase 7 architecture study: origin root vs net-change ledger

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Comparison of the two architectures for branch net DIFF, from the measurements in
[`BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md)
against the criteria pre-registered in
[`BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md). Prototype
only, so production is unchanged. Earlier documents are kept as written:
[`BRANCH_NET_DIFF_VALIDATION.md`](BRANCH_NET_DIFF_VALIDATION.md) (7a, architecture A),
[`BRANCH_NET_DIFF_LEDGER_RESEARCH.md`](BRANCH_NET_DIFF_LEDGER_RESEARCH.md) (design of B).

Labels: **[F]** verified fact or exact count; **[Ms]** measured timing (one laptop, not idle);
**[H]** hypothesis; **[R]** recommendation.

## 1. The two architectures

* **A, origin root:** each derivative branch retains its fork-time root, a second root reference
  next to `current`. DIFF walks both roots in lockstep and skips pointer-equal subtrees. It needs
  only an engine change (about 30 lifecycle lines), but it **changes the ownership topology**: the
  fork version stays referenced for the derivative's lifetime.
* **B, net-change ledger:** each derivative keeps a hash map `key → {baseline entry or absent,
  kind}`, with a record only while the key's current state differs from its fork-time state. The
  baseline is a retained reference to the fork-time entry: entries only, no table, no root. A
  derivative's SET and DEL capture the baseline on the first write of a key (an extra lookup) and
  reconcile the record after the write. DIFF iterates the map.
  * **B′** is the same design on an array hash map (swap-remove), after B's open-addressing map
    showed a tombstone pathology.

## 2. Criteria (pre-registered) and verdicts

| Criterion | B (hash map) | B′ (array map) |
|---|---|---|
| LC1 oracle, invariants, record count | **pass** (277,106 DIFFs, 0 mismatches) | **pass** (278,799) |
| LC2 every injected allocation failure leaves state unchanged | **pass** (35,911 verified, 0 swallowed) | **pass** (35,880) |
| LC3 allocation sweep | **pass** (3,418 runs) | **pass** (3,414) |
| LC4 pins entries only; DIFF 0 allocations; teardown 0 bytes | **pass** | **pass** |
| LC5 mutation survey | 12 / 12 (it ran before the plan; it first exposed a missing leak check) | 12 / 12 |
| LW1 `main` writes within t, counts identical | counts identical; time 5 / 6 SET windows (one at 1.096) | counts identical; one window at 1.165 |
| **LW2 derivative writes ≤ 1.25x (windows ≥ 10k)** | **fail**: fork 1.53-1.68x, fresh 1.53-1.79x, drop 1.27-1.53x, parentrw 1.19-1.51x, DEL fork 1.37-1.76x | **fail**: fork 1.45-1.61x, fresh 1.46-1.52x, DEL fork 1.35-1.57x |
| LW3 keeps in-place recovery | **pass** (in-place share equals ctl in every window) | **pass** |
| LW4 revert / delete+reinsert ≤ 1.5x | **fail**: up to 19.6x / 10.0x (tombstones) | **pass**: ≤ 1.48x / 1.32x |
| LW5 BRANCH+DELBRANCH ≤ ctl + 10 ns | **pass** (42 vs 38 ns) | **pass** (40 vs 38) |
| LD1 untouched and cancelled-only DIFF ≤ 1 µs | **pass** | **pass** |
| LD2 B ≤ A at 1% of 1M | **pass** (137 µs vs 2.21 ms) | **pass** (88 µs) |
| LD3 LIMIT 100 ≤ 50 µs | **pass** (≤ 2.8 µs; A ≤ 26.8 µs) | **pass** |
| LM1 fork without mutation allocates no ledger bytes | **pass** | **pass** |
| LM2 B pinned ≤ A pinned in every scenario | **pass** | **pass** |
| LM3 ledger ≤ 64 B per record | **fail** at 1k and 1M records (67.6, 69.2 B) | **fail** at 100k (70.7 B) |
| LM4 0 records after cancellation; 0 bytes after deletion | **pass** (capacity stays until deletion) | **pass** |

**Pre-registered decision rule:** "B preferred" requires LW2. It fails for B and for B′, materially
(> 1.25x). "A preferred" applies when B materially harms writes *and* A's measured costs are
acceptable. A's costs are those of 7a (verdict CONDITIONAL); this suite reproduced them (section 3).
**The rule therefore selects A, under 7a's conditions.**

## 3. The ten dimensions

| # | Dimension | A: origin root | B / B′: ledger |
|---|---|---|---|
| 1 | Correctness complexity | **[F]** one invariant: a retained root is never written (the existing frozen-witness rule). DIFF is a read-only traversal (188 lines) | **[F]** four invariants (a record exists ⇔ net change; lazy capture is correct because only the branch writes its keys; baselines are retained and immutable; entries only), a reconciliation table of SET/DEL × record/no record, and value equality. More states to get right: 12 mutants were needed to cover them |
| 2 | Atomicity / OOM | **[F]** nothing new can fail: two retains after the last fallible step | **[F]** atomic by ordering: reserve and copy (fallible, invisible) → retain → HAMT write (undo two infallible steps on failure) → infallible commit. Verified by 35,911 injected failures and the sweep. Relies on std's reserve-then-commit contract. One ordering bug, the reservation after the write, is exactly the atomicity hazard, and the tests catch it |
| 3 | SET/DEL overhead (whole-run mean over 1M SETs / 300k DELs, X/ctl) | **[Ms]** 1.00x when the parent is alive (the common case); transient losses where the fork version stays shared: drop 1.04x, parentrw 1.06x, childrw 1.11x SET (first 1k writes up to 1.59x, gone after about 100k); `main` 1.02x | **[Ms]** persistent on every derivative: fork 1.56x, fresh 1.73x (B′ 1.50x), drop 1.50x, parentrw 1.47x, repeat 1.14x; DEL fork 1.61x (B′ 1.52x). Faster than ctl only when the parent writes after the child rewrote (0.84-0.96x SET, 0.79-0.84x DEL: frees are deferred to branch deletion). `main` 1.01-1.05x |
| 4 | Allocation overhead | **[F]** extra path copies where recovery is lost (e.g. 2.16 vs 1.00 allocations per write in drop 10k-30k) | **[F]** index allocations identical to ctl in every window; plus ledger map growth and a key copy per ADDED key (sweep scripts: 3,126 index + 156 ledger vs A's 3,570) |
| 5 | Memory retention | **[F]** 0 while the parent keeps the fork version; when both sides diverge it pins paths: 2.83 / 16.3 / 104.9 MB after 10k / 100k / 1M same-key overwrites on both sides | **[F]** entries only, always ≤ A's pinned (0.92 / 9.2 / 92 MB in the same rows), **plus** the map itself: 43-71 B per changed key **even when nothing is pinned** (69 MB for 1M changed keys with the parent idle, where A has 0). Totals over the 13 memory scenarios: B is better in 7, worse in 6: whenever only the children write (including 10 children of one snapshot) and at 1M both-sides (161 vs 105 MB). Capacity stays after reverts until the branch is deleted |
| 6 | DIFF performance (1M keys, cold) | **[Ms]** proportional to written paths: 0.33 ms (0.1%), 2.2 ms (1%), 12 ms (10%), 60 ms (100%); **cancelled changes cost like real ones** (2.3 ms for 1% no-op rewrites, 29 ms at 10M) | **[Ms]** proportional to net changes: 19 / 137 µs / 1.4 / 15 ms (B′ 12 / 88 µs / 0.95 / 6.7 ms); cancelled changes 42-583 ns at every size; LIMIT 100 ≤ 2.8 µs. 9-22x faster than A on real changes, up to 10⁶x on cancelled ones |
| 7 | Revert handling | **[F]** DIFF result exact; cost stays (privatized paths are walked). Write cost unaffected | **[F]** exact; the record disappears. B: write-path pathology under revert churn (tombstones, 15.5x whole run); B′: 1.39x |
| 8 | Nested branches | **[F]** independent snapshots; a deleted middle branch's version stays pinned by its children's origins (1.70 / 1.78 MB in the chain test) | **[F]** independent ledgers; deleting a parent leaves only the child's baseline entries (0.46 MB) |
| 9 | Implementation complexity | **[F]** engine ~30 lines + DIFF traversal 188 lines; no index API change; 8 tests and 3 fixtures encode the old invariant (7a) | **[F]** in the prototype: 241 added engine lines (of which about 110 are reconciliation, free and DIFF; the rest are the byte counter, test checks and the `diffByGet` variant), 19 in `branch.zig`, a 76-line index appendix; **new index API** (entry handle, retain/release, accessors); `checkRefcounts` and `census` must learn about external entry owners; a teardown leak check; tests that construct `Branch` literals change; the "entries are owned only by the trie" assumption ends |
| 10 | Fit with ownership-aware mutation | **[F]** changes the topology: fork-time tables stay shared, so in-place mutation is lost where it would otherwise return. Measured as transient | **[F]** preserves the topology exactly (counts = ctl). **[Ms]** But it adds CPU to the derivative's write path, which 6.3b/6.4b optimized, and the cost does not fade |

## 4. Interpretation

* **The concern behind this study was A's loss of in-place recovery. It is real, and it is
  bounded and transient.** It appears only when the fork version would otherwise be released or
  privatized (parent deleted, parent rewrote, child rewrote then parent writes). It peaks at
  1.5-1.6x in the first thousand writes and averages 1.04-1.11x over a million. In the common fork
  case (parent alive) A costs nothing on writes.
* **B removes that loss exactly, but replaces it with a larger, permanent cost.** Every first write
  of a key on a derivative pays a baseline lookup and a map insert, and every write a map lookup. In
  the BRANCH → MUTATE → DIFF → DISCARD workflow the derivative is the branch that receives the
  writes, so B's cost lands on the workload DIFF exists for. **[H]** The overhead grows with ledger
  size, which suggests cache misses on the map rather than a fixable constant.
* **B wins decisively on DIFF.** Cost proportional to net changes, cancelled churn free, and LIMIT
  in microseconds. If DIFF latency, or DIFF after heavy churn, were the product priority, B′ would
  be the better design.
* **Memory is a split decision:**
  * B pins far less when both sides diverge;
  * B always pays its map (43-71 B per changed key), so it costs more when only the child writes,
    which is the common experiment pattern;
  * B also costs more at the extreme of 1M same-key overwrites.

## 5. Recommendation [R]

* **Architecture: origin root (A),** if and when DIFF is implemented, under the conditions of 7a:
  * bounded LIMIT;
  * documented costs;
  * approval of the listed test edits;
  * the full gates re-run on the real implementation, including the unforked SET/DEL path.

  That is what the pre-registered rule selects. The measurements support it: A's write cost is zero
  in the common case and transient elsewhere, while the ledger's write cost is 1.5-1.7x on every
  derivative and does not fade.
* **Do not adopt the ledger in its measured form.** It meets every correctness and atomicity
  criterion (its OOM design is sound and was tested hard), but it fails the write-path criterion
  materially. It also needs new index API and verification surface.
* **What would change this:**
  * product evidence that DIFF latency after heavy churn, or very large change sets, matters more
    than derivative write throughput;
  * or an optimization that removes most of B′'s first-touch cost. The candidate is capturing the
    replaced entry inside `setConsuming` / `deleteConsuming` instead of a separate lookup. That
    edits the 6.3b/6.4b hot paths (L87 sensitivity) and does not address the map-insert miss,
    so it is not recommended now. **[H]** It is unmeasured.
* **Whether to implement DIFF at all** is still open: there is no product evidence in the
  repository (7a). This study does not change that.
* **Next phase:** none started. If you choose to proceed, it is 7b with architecture A. Otherwise
  DIFF stays deferred and this prototype remains the reference.

## 6. Risks and limitations of this study

* One laptop, not idle (load average about 1.8-2.7); per-window noise between identical code is up
  to about 14% (prod vs ctl). The conclusions rest on effects of 1.5x and more and on exact counts,
  not on small differences.
* B′ was added after the main suite. It is labelled as such, and its comparison uses a
  same-session ctl and B.
* Only 16 B keys / 64 B values; no large-value or Zipf write workloads for the ledger; no
  server-level runs.
* The ledger is one design point: lazy capture, stored kinds, a std map. Other maps or eager
  capture were evaluated on paper only (research document, section 3).
* The prototype's `Branch` is 56-72 B against production's 32 B. Both architectures grow it, so it
  is not a differentiator.
* The whole-run means weight windows by length; early-window penalties matter more for short-lived
  branches, where A's transient cost counts relatively more. In the first 10k writes B's derivative
  overhead (1.46-1.63x) is comparable to A's worst case (1.56-1.59x), but B pays it on every
  derivative, A only where recovery is lost.
