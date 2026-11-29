# Phase 7 decision record: branch net DIFF

**Status: closed as a research phase, 2026-11-30.** DIFF is **not implemented** in production.
This record is authoritative for the outcome. The Phase 7 reports it links are kept as written,
including the "next phase" recommendations they made at the time, which this decision supersedes.

## Decision

1. **If DIFF is ever implemented, the preferred architecture is the origin root (A):** an
   immutable fork-time root retained per derivative branch, with DIFF as an aligned traversal of
   origin and current that skips shared subtrees.
2. **The net-change ledger (B / B′) is rejected in its measured form,** for three reasons:
   * its permanent per-write overhead on derivative branches;
   * the revert-churn pathology of B (fixed in B′ by changing the map, at the same first-write
     cost);
   * the extra ownership and accounting surface it needs: external entry owners, new index API,
     checker and census changes.
3. **The origin root is not approved for production implementation.**
4. **DIFF is deferred.** There is no demonstrated product requirement and no evidence of
   sufficient demand. Nothing in the repository shows a user of the BRANCH → MUTATE → DIFF →
   DISCARD workflow.
5. **Phase 7b is not approved and not scheduled.** No DIFF implementation task is agreed.
6. **The decision is conditional.** It may be revisited if a concrete use case emerges (section 4).

The provisional product semantics recorded during the phase are not decisions to build anything,
but they stay the starting point if DIFF is revisited:
* DIFF only on derivative branches; `DIFF main` errors;
* `[kind, key]` output, no values;
* LIMIT with a `more` flag;
* no total count.

## Basis: findings to preserve

Labels: **[F]** verified fact or exact count; **[Ms]** measured timing (one laptop, not idle);
**[H]** hypothesis.

### Architecture A, origin root

From 7a ([validation](BRANCH_NET_DIFF_VALIDATION.md), [results](BRANCH_NET_DIFF_BENCHMARK_RESULTS.md)),
re-measured in the architecture study.

* **Correctness [F]:**
  * 7a: 697,224 fuzz DIFF comparisons plus 1,140 directed comparisons, all equal to an independent
    oracle (5 hash configurations, nested forks, deletions); 10 / 10 mutants caught; 0 allocations
    in every DIFF.
  * Architecture study: 260,365 oracle DIFFs, 33,021 injected allocation failures each verified to
    leave the state unchanged, and a 3,706-run allocation sweep.
* **Traversal [Ms]**, 1M keys, cold:
  * 42 ns untouched; 342 µs / 2.28 ms / 11.9 ms / 58.9 ms at 0.1 / 1 / 10 / 100% changed;
  * against a full comparison: about 93x / 14x / 3x / 1x (7a);
  * LIMIT 100 in 2.8-30 µs (7a).
  * The model's work counts matched to within 1%, but its time advantage did not. The 393x / 50x
    the model predicted became 93x / 14x. A sparse cold object costs about 4x a dense one; that
    explanation is **[H]**.
  * Cost follows the keys *written*, not the keys changed: cancelled changes cost like real ones
    (2.3 ms at 1% of 1M, about 29 ms at 10M).
* **Memory [F]:**
  * Pinned bytes are exact; two independent methods agree to the byte in all 90 records of 7a.
  * Pinned is 0 unless both sides diverge or a parent is deleted. Then it is 0.69 / 6.3 / 48 MB
    after 10k / 100k / 1M random writes on each side (7a), or 2.83 / 16.3 / 104.9 MB when both
    overwrite the same 10k / 100k / 1M keys (architecture study), on a 105 MB tree.
  * Deleting branches reclaims exactly.
* **Mutation economics:**
  * **[F]** Allocation and in-place counts are identical to the control wherever the origin does not
    change ownership.
  * **[Ms]** Writes to a fork with the parent alive cost 1.00x. Where the origin keeps the fork
    version shared, in-place recovery is lost transiently:
    * parent deleted;
    * parent rewrote;
    * child rewrote, then the parent writes.

    The loss is up to about 1.6x in the first 1,000 writes, 1.04-1.11x averaged over 1M writes, and
    gone after about 100k.
  * **[F]** Adopting A would edit 8 existing production tests, 3 test fixtures, 3 checks, and the
    `commands.zig` error mapping. They encode "one root reference per branch" or "a fork regains
    exclusivity when its parent is dropped".
* **The early unforked-DEL gate (7a criterion W1):**
  * 7a measured the first 1,000 DELs on a never-forked engine at +6.2%, and +6.6% on a repeat,
    against a 5% tolerance; that was the reason for 7a's strict NO-GO.
  * The architecture study (a later session, fresh build) measured the same window at 1.023x,
    within tolerance. Its prod-vs-ctl noise in that window was 1.044.
  * **Status:** not reproduced in the third measurement; inconclusive.
  * **[H]** The suspected mechanism, the larger `Branch` value looked up on every write (32 → 56 B),
    is unverified.
  * Any future implementation must re-gate this window on the real code.

### Architecture B / B′, net-change ledger

From the [architecture study](BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md),
[results](BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md) and [design](BRANCH_NET_DIFF_LEDGER_RESEARCH.md).

* **Correctness and atomicity [F]:**
  * B: 277,106 oracle DIFFs; 35,911 injected allocation failures, each leaving the state unchanged,
    none swallowed; a 3,418-run sweep; 12 / 12 mutants.
  * B′: 278,799; 35,880; 3,414; 12 / 12.
  * The ordering is reserve-then-commit: fallible reservation and key copy, then the HAMT write
    with infallible undo on failure, then an infallible record insert. It relies on std's
    reserve-then-insert contract.
  * The mutation survey first found a gap in the *checks*: a ledger leak went undetected until a
    teardown leak check was added.
* **Ownership [F]:** index allocation, byte and in-place counts are identical to the control in
  every window. The ledger never changes the topology, and keeps in-place recovery where A loses it.
* **Persistent write overhead [Ms]**, whole-run mean against the control, B / B′:

  | Workload | B | B′ |
  |---|---:|---:|
  | writes to a fork | 1.56x | 1.56x |
  | first touches | 1.73x | 1.50x |
  | after a parent drop | 1.50x | 1.48x |
  | after a parent rewrite | 1.47x | 1.47x |
  | hot-key repeats | 1.14x | 1.21x |
  | DEL on a fork | 1.61x | 1.52x |

  * It does not fade with time.
  * **[H]** It is cache misses on a growing map plus the extra baseline lookup (not decomposed).
  * The ledger is faster than the control only when the parent writes after the child rewrote
    (0.84-0.96x SET), because frees are deferred to branch deletion.
* **Revert churn [Ms]:**
  * B (open-addressing map): up to 19.6x on SET-then-revert and 10x on delete-then-reinsert, from
    tombstones (15.5x / 7.1x whole run; p99 up to 16 µs).
  * B′ (array map, swap-remove): 1.39x / 1.28x whole run, at most 1.48x / 1.32x, with normal
    latency tails. The first-write overhead is unchanged.
* **DIFF advantage [Ms]**, 1M keys, cold:
  * 1% changed: B 137 µs, B′ 88 µs, against A's 2.21 ms;
  * 100% changed: 15 / 6.7 ms against 60 ms;
  * cancelled changes: 42-583 ns against about 2.3 ms;
  * LIMIT 100: about 2-3 µs against 6-27 µs.
  * The cost follows net changes.
* **Memory [F]:**
  * The ledger pins entries only, always ≤ A's pinned bytes.
  * But its map costs 43-71 B per changed key even when nothing is pinned: 69 MB for 1M changed
    keys with the parent idle, where A has 0.
  * With 1M same-key overwrites on both sides it totals 161 MB against A's 105 MB.
  * Over 13 memory scenarios B is better in 7 and worse in 6.
* **Complexity [F]:**
  * about 241 added engine lines in the prototype, of which about 110 are core logic;
  * a new index API (entry handles, retain / release, accessors);
  * `checkRefcounts` and `census` must learn about external entry owners;
  * a teardown leak check for ledger memory.

### Lifecycle and nested branches (both) [F] / [Ms]

* BRANCH + DELBRANCH costs 37-42 ns for every engine.
* Deleting a child with 1M changes:

  | Control | A | B | B′ |
  |---:|---:|---:|---:|
  | 48.4 ms | 48.8 ms | 58.8 ms | 57.2 ms |

* After the parent overwrote the same 100k keys, deleting the child costs:

  | Control | A | B |
  |---:|---:|---:|
  | 12.9 ms | 26.2 ms | 17.1 ms |

* Nested baselines are independent in both architectures. A deleted middle branch stays pinned by
  its children under A (1.70 MB in the chain test) and not under B (0.46 MB of entries).

## Limitations of the evidence

* One laptop (Apple A18 Pro, 8 GiB, macOS), not idle (load average 1.4-2.8). Identical code
  differs by up to about 14% per window. The conclusions rest on exact counts and on effects of
  1.5x or more.
* All measurements were made on generated prototype copies, not on a production implementation.
  The prototypes' `Branch` layout (56-72 B) differs from production's (32 B).
* Workloads: 16 B keys and 64 B values only.
  * No large-value runs; no Zipf write workloads for the ledger.
  * No server-level (RESP, lock contention, reply buffer) measurements.
* B′ and two repeat runs were added after the pre-registered suites and are labelled as such.
* Strict pre-registered verdicts that did not pass are recorded as they fell:
  * 7a: P2 at 93x < 100x, P6 at 3.5x > 3x, W1 (see above);
  * architecture study: LW2 for B / B′, LW4 for B, LM3.
  * Two documented deviations from the strict rules were judgement calls, not results: the 7a
    CONDITIONAL in place of a strict NO-GO, and preferring A.

## Revisiting the decision

Revisit only with a concrete use case that shows what DIFF is needed for, by whom, and at what
divergence and dataset size. The questions that would need answers are in
[`BRANCH_NET_DIFF_RESEARCH.md`](BRANCH_NET_DIFF_RESEARCH.md) section 8 and
[`DIFF_RESEARCH.md`](DIFF_RESEARCH.md) section 6.

If DIFF is then implemented with A, the 7a conditions apply:
* LIMIT is always bounded, and the documentation says it bounds output, not work;
* the costs are documented;
* the listed test edits are approved;
* the full gates are re-run on the real implementation, including the unforked SET/DEL window.

If the use case makes DIFF latency after heavy churn the priority, the ledger would be the one to
reconsider (B′, not B). Its first-write overhead would then be the price to weigh. Capturing the
replaced entry inside the HAMT write is an unmeasured idea **[H]** that would touch the 6.3b / 6.4b
hot paths.

## Artifacts

All Phase 7 documents, harnesses and raw results are indexed in [`README.md`](README.md).
