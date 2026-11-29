# Phase 7 research: branch net changes (derivative DIFF)

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Research only, at commit `dc0f5e8`. No production code, test, build file or commit was touched.
The question: can each branch report its **net changes since its own fork point**
(`DIFF experiment`), by keeping an immutable `origin_root` next to its `current_root`?

This narrows the generic two-branch DIFF studied in [`DIFF_RESEARCH.md`](DIFF_RESEARCH.md). That
report's traversal analysis (its section 2) still applies here. Its public API (section 5.2,
`DIFF from to`) is **superseded** by section 6 below. The benchmark plan is in
[`BRANCH_NET_DIFF_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_BENCHMARK_PLAN.md).

Labels: **[F]** verified in the code or in an existing measurement; **[M]** model (shape arithmetic,
not timing); **[H]** hypothesis; **[R]** recommendation, not a decision.

## 0. Summary

* **[F] Feasible with no change to the index.** An `origin_root` is one more `retain` of the
  source's root at `BRANCH` time, and one more `release` at `DELBRANCH`. It costs no allocation, no
  copy, and nothing on the write path. The existing ownership rule already guarantees it stays
  immutable: a retained root is never written in place, which is the "frozen branch" invariant the
  ownership fuzz verifies. It stays valid through any mutation, deletion or re-creation of the source
  branch, because it is a reference to a version, not to a branch.
* **[F] An origin is exactly a hidden frozen branch at the fork point.** Every cost follows from
  that, and most of it is already measured. While the parent still holds the fork version unchanged,
  an origin costs **0 bytes and changes no write path**. Costs appear only when the fork version
  would otherwise be freed or privatized:
  * the parent rewrites or deletes data: the origin pins the superseded part, measured 2.81 / 15.7 /
    70.4 MB after 10k / 100k / 1M uniform writes at 1M keys; at most the whole fork version, 105 MB;
  * the parent branch is deleted: the derivative no longer regains in-place writes and stays on the
    measured post-fork curve, 1.7x at 10k-30k writes falling to about 1.0x after 100k.
* **[F] DIFF(origin, current) is a pure function of the two states.** SET-back, insert-then-delete,
  delete-then-reinsert and identical rewrites all produce no output. That holds because values are
  compared by bytes, not because of pointers.
* **[F]/[M] Cost depends only on the derivative's own writes,** not on the parent's activity: the
  parent's writes never touch the origin or the derivative. The cost is the union of the paths of
  keys the derivative *wrote*, so no-op writes cost work but produce no output. Model at 1M keys:
  393x / 50x / 6.8x less work than a full comparison after 1k / 10k / 100k written keys.
* **[R]** Store `origin` in `Branch`. For `main`, the origin is the empty root, so `DIFF main` lists
  everything. Use the allocation-free aligned traversal (B0). The public command is
  `DIFF branch [LIMIT n]` → `[more, [[kind, key], …]]` with
  `kind ∈ {added, updated, removed}`, no values, and n limiting *reported changes*: the walk stops
  at n + 1.
* **[R] Next phase:** 7a, a prototype on generated copies that measures retention, write impact and
  DIFF cost against pre-registered criteria. Then 7b, the engine change plus command. 7b changes the
  "one root reference per branch" invariant and **requires editing existing tests** (section 5.4).
  That edit is a decision for the user, not an implementation detail.

## 1. Current architecture, verified

| Question | Answer | Evidence |
|---|---|---|
| What is a branch? | `{name, root}`; the branch owns exactly one reference to `root` | [`branch.zig:7-12`](../../src/engine/branch.zig#L7-L12) |
| Branch creation | `createBranch(name, from)`: dupes the name, inserts `{name, source.root}`, then `retain(source.root)` (O(1), no copy). Failure before the retain leaves nothing behind | [`engine.zig:80-88`](../../src/engine/engine.zig#L80-L88) |
| `main` | created at `init` with `emptyRoot()` (no allocation) | [`engine.zig:46-60`](../../src/engine/engine.zig#L46-L60) |
| Deletion | `fetchRemove`, `release(root)`, free name; `deinit` releases every branch root | [`engine.zig:65-72`](../../src/engine/engine.zig#L65-L72), [`:92-96`](../../src/engine/engine.zig#L92-L96) |
| Rename | does not exist (no engine function, no command) | [`commands.zig:5-17`](../../src/server/commands.zig#L5-L17), command table |
| Server policy | `DELBRANCH` refuses `main` and the connection's own branch | [`commands.zig:162-175`](../../src/server/commands.zig#L162-L175), L47 |
| `retain` / `release` | `retain` increments the root table's `refs`; `release` decrements it and frees recursively what reaches zero, immediately and exactly | [`trie_index.zig:289-301`](../../src/engine/trie_index.zig#L289-L301), [`:1084-1093`](../../src/engine/trie_index.zig#L1084-L1093) |
| Meaning of `refs` | table: parent slots plus `Root` owners pointing at it; entry: slots pointing at it | [`trie_index.zig:25-26`](../../src/engine/trie_index.zig#L25-L26) |
| When a write is in place | only along a top-down chain of `refs == 1` from the writer's root; from the first shared table down, the path is copied (`setBelowShared`, `deleteBelowShared`, whole path if the root is shared) | [`trie_index.zig:875-881`](../../src/engine/trie_index.zig#L875-L881), [`:566-571`](../../src/engine/trie_index.zig#L566-L571) |
| Who may hold a `Root` | every holder must `retain`; an un-retained copy dangles after an in-place write (L63a, L67a) | `index.zig` contract, LIMITATIONS L63, L67 |
| Verification today | `checkRefcounts` needs *exactly* the live roots, one per owner; `collectRoots` passes one per branch; fuzz invariant: live root refs == branches; frozen branches keep their `physicalDigest` | [`engine.zig:150-172`](../../src/engine/engine.zig#L150-L172), [`trie_index.zig:1445-1465`](../../src/engine/trie_index.zig#L1445-L1465), [`ownership_test.zig:593`](../../src/tests/ownership_test.zig#L593), [`TESTING.md`](../TESTING.md) invariants 3 and 6 |

**Is an immutable `origin_root` feasible? [F] Yes.** An `origin` field set to `source.root`, plus a
second `retain`, makes the branch a holder of the fork version. By the ownership criterion, no
writer can modify a table reachable from a retained root. Such a table either has `refs ≥ 2`, or
lies below one that does on every writer's path, so the top-down `refs == 1` check stops above it
and copies. This is the existing guarantee "a write must never change another branch". The fuzz
checks it with frozen witnesses: about a quarter of the new branches in the fuzz are frozen at once
([`ownership_test.zig:391-392`](../../src/tests/ownership_test.zig#L391-L392)), and each must keep
its root pointer, `physicalDigest` and `shapeDigest`.

**Does it survive the source's lifecycle? [F] Yes.**
* **Mutations of the source:** the source's next write finds its root table shared (refs ≥ 2) and
  path-copies, as it does today right after any fork.
* **Deletion of the source:** `release` of the source's root only decrements, because the origin
  still holds it.
* **Re-creating a branch under the old name:** irrelevant, because origins are versions, not names.
* **Rename:** does not exist.

## 2. The baseline snapshot model

### 2.1 Reference counts and ownership

**[F]** At `BRANCH exp` (from `main`) the fork root table has `refs = 3`: `main`, `exp.current`
and `exp.origin`. Today it has 2. From then on, an origin behaves exactly like a third branch that is
never written. Consequences, all from the in-place criterion:

| Situation | Today | With `origin` |
|---|---|---|
| `main` alive and not writing; `exp` writes | `exp` privatizes each fork table on first touch (`fork` arm) | **identical**: `main` already keeps every fork table shared |
| `main` writes while `exp` lives | `main` privatizes on first touch (`forkmain` arm), except on paths `exp` already rewrote, where `main` is the sole holder again and writes in place | identical, except those paths stay shared (origin), so `main` copies each such table once |
| `main` (or any parent) deleted while `exp` lives | `exp` becomes sole holder and returns to in-place writes (`drop` arm) | **no recovery**: the origin keeps the fork tables shared; `exp` keeps privatizing on first touch |
| `exp` deleted (DISCARD) | `main` regains exclusivity | identical: both of `exp`'s references are released |
| `exp` forks `exp2` | `exp2` shares `exp.current` | `exp2.origin = exp.current` at that moment, an independent version |

So the origin changes ownership tiers only by keeping the fork version multiply-owned for the
derivative's whole lifetime. The only performance-visible cases are a parent that is deleted, and a
parent writing on paths the derivative has already rewritten. Via RESP, `main` cannot be deleted,
so for forks of `main` only the second case is reachable. For nested branches both are.

### 2.2 Memory retention

**[F]** Extra memory caused by an origin = bytes reachable from the fork version that no other live
root reaches. That is exact, by refcounting. It is 0 while the parent keeps the fork version, and
at most the fork version itself. Measured analogues
([`results/branch/phase63b/compare.md`](../../bench/profile/results/branch/phase63b/compare.md), 1M
keys, 16 B / 64 B, post-6.3b engine):

| After the derivative wrote (uniform updates) | Δ index live bytes, parent alive (measured) | Freed by deleting the parent today | Freed with an origin |
|---:|---:|---:|---:|
| 10,000 | 2.81 MB | 2.81 MB | **0** (pinned by the origin) |
| 100,000 | 15.7 MB | 15.7 MB | **0** |
| 1,000,000 writes (≈ 632k distinct keys) | 70.3 MB | 70.4 MB | **0** |

The same amounts are pinned when the parent keeps writing instead (the `forkmain` symmetry,
BRANCH_REPORT section 2). Zipf 0.99 needs 1.7 / 8.3 / 29.6 MB at the same write counts. Upper bound:
the whole fork version, 104.9 MB of index for 1M keys. This happens when both sides replace
everything. All of it is released at `DELBRANCH` of the derivative, exactly. Deleting `exp` then
frees its exclusive part *and* its origin's exclusive part in one synchronous pause (L35; measured
58 ms for 911k blocks).

**Risk [H]:** a *long-lived* derivative of a busy parent pins an ever-larger old version, up to a
full copy. For the intended short BRANCH → MUTATE → DIFF → DISCARD cycle it is transient. Nothing in
the minimal API lets a user drop or advance a baseline, which is an open question (section 8).

### 2.3 Allocations and write overhead

**[F]** No allocation at fork or at write time. `createBranch` gains one `retain` (an integer
increment on the root table plus a counter). `deleteBranch` and `deinit` gain one `release`. The
`Branch` value grows by one `Root` (16 bytes) in the branch map. The write path (`setConsuming`,
`deleteConsuming`) is not changed and sees only different `refs` values, in the cases of 2.1.
Measured cost of the "no recovery" case: it equals the post-6.3b `fork` arm against the `base` arm.
At 1M keys, uniform updates: 232 vs 137 ns (10k-30k writes), 179 vs 139 (30k-100k), 148 vs 147
(100k-300k). That is a penalty decaying from 1.7x to none. It applies *after* a parent deletion
that would otherwise have restored in-place writes.

### 2.4 Complexity and correctness risk

Low, and concentrated in the engine (about 10 lines: field, two retains, two releases,
`collectRoots`). The real risks:

* **An origin stored without `retain`** would be an un-retained `Root` copy. That is the L63a/L67a
  hazard: it would dangle after the branch's first in-place write. The existing frozen-witness
  checks would catch it if origins become witnesses.
* **`collectRoots` must include origins,** or `checkRefcounts` fails. That is a good alarm, not a
  silent bug.
* **The invariant "one root reference per branch" becomes two.** Existing tests encode the old
  invariant and the old recovery behaviour (5.4).
* **OOM:** both retains come after the last fallible step (`putNoClobber`), as today. Nothing new can
  fail.

## 3. The DIFF algorithm

### 3.1 Traversal

The aligned simultaneous descent of [`DIFF_RESEARCH.md`](DIFF_RESEARCH.md) section 2.1 applies with
`a = origin`, `b = current`:

```
diff(origin, current):
    if origin.node == current.node: return                 # untouched branch, O(1)
    null on one side: every entry on the other side is added / removed
    diffTables(o, c, level):
        if o == c: return                                  # same table: identical subtree
        level 13: compare the two buckets as sets (pointer first, then key bytes)
        for each fragment in o.bits | c.bits:
            equal raw slots          -> skip (same entry or same table)
            slot on one side only    -> all entries under it: added / removed
            entry / entry, same key  -> value bytes differ ? updated : nothing
            entry / entry, other key -> removed(origin's), added(current's)
            entry / table (either)   -> enumerate the table, match the lone key, compare its value
            table / table            -> diffTables(level + 1)
```

**[F] Why this is efficient without sorting or per-key lookups.**
* A key's slot at every level is `fragment(hash, level)`, and both roots belong to one `TrieIndex`
  with one seed and hash function, so the two trees are aligned by construction.
* The shape is canonical: there is no rebalancing, and the shape of a prefix depends only on the
  keys under it. So equal content never appears under different shapes.
* The only shape disagreements are local: a slot present on one side, entry vs. subtree, or two
  single entries. Each is resolved by looking at no more than the subtree that must be reported
  anyway.

**[F] Why skipping is sound.** Equal table pointers are one piece of memory. Entries are immutable
after `newEntry` ([`trie_index.zig:1057-1070`](../../src/engine/trie_index.zig#L1057-L1070)). The
DIFF runs within one engine call, single-threaded (L18) and under the server mutex (L40), so
nothing changes during it.

**What pointers do *not* prove.** Unequal pointers do not mean unequal content. Every SET allocates
a new entry ([`trie_index.zig:918`](../../src/engine/trie_index.zig#L918)) and privatizes its path,
even for an unchanged value. So the walk must reach the entries and compare bytes.

**Resources.** Recursion ≤ 14 levels; no heap, no `retain`, no `refs` write. DIFF cannot fail with
`OutOfMemory`, and it does not affect later writes.

### 3.2 Cost

**[F]** The origin and current share everything except the paths the **derivative itself** wrote
since the fork. Writes by the parent build the parent's own tables and touch neither root. Work is
therefore

```
Σ over differing table pairs (slots_o + slots_c) + differing entries (key + value compare)
  + one-sided subtrees + Σ bucket b_o·b_c + output
```

That is O(1) for an untouched branch and ≤ O(n_origin + n_current) always. It is **independent of
parent activity**, which is an improvement over a two-way DIFF.

**[M]** `python3 bench/profile/model_diff.py 1000000 1` models exactly this one-sided case. For k
distinct keys written by the derivative, against an aligned full comparison:

| k (distinct written) | 10 | 100 | 1,000 | 10,000 | 100,000 | 300,000 | all |
|---|---:|---:|---:|---:|---:|---:|---:|
| table pairs visited | 36 | 293 | 2,328 | 16,145 | 91,978 | 186,628 | 308,082 |
| objects read (both sides) | 92 | 786 | 6,656 | 52,290 | 383,956 | 973,256 | 2,616,164 |
| full comparison / B0 | 28,437x | 3,329x | 393x | 50x | 6.8x | 2.7x | 1.0x |

At 100k keys, divide the advantage by about 10 (49x at k = 1,000). The ratio is governed by k/n.
Zipf-skewed writes cost what their *distinct* key count costs: positions are hashed, so hot keys
have no tree locality.

**[H]** Absolute magnitudes are unmeasured: µs for ≤ 100 changes, about 1-3 ms for 10k, tens of ms
for a full 1M-key walk (anchored on `release`'s 36-89 ns per block, BRANCH_REPORT section 5).

## 4. Correctness and edge cases

**Guarantee [F]:** the output is exactly the difference of the two key→value maps, by byte equality
of keys and values, whatever the history. That rests on four conditions:

1. the origin is immutable: a retained root plus the in-place criterion, verified by the frozen
   witnesses;
2. every entry is on its hash path (`checkStructure`);
3. both roots are in one index, with one deterministic hash and seed;
4. the DIFF is atomic with respect to writes.

**Assumptions it relies on:** callers serialize engine access (L18); no un-retained `Root` copies
exist (L63a, L67a); `hash_fn` is deterministic (`Options` doc).

| Case | What the structure looks like | DIFF result | Cost |
|---|---|---|---|
| SET back to the original value | new entry, privatized path | nothing (value bytes equal) | path + one value compare |
| Insert, then delete | tables privatized, then canonical collapse restores the shape; slots raw-equal to the origin | nothing | path, no entry dereference |
| Delete, then reinsert the same value | new entry, possibly a different place in a bucket | nothing | path + compare |
| Identical value rewrite | as SET back | nothing | as above, per written key |
| Zero net changes, untouched | `origin.node == current.node` | nothing | O(1) |
| Zero net changes after many writes | physically divergent | nothing | ∝ written keys (the no-op case) |
| Large divergence | most tables differ | all changes | → full walk; output dominates |
| Collapsed nodes | an entry moved up (or down after a split) between origin and current | entry/table case: the lone key is matched by key, the rest reported | ∝ subtree |
| Empty origin (`main`, or a fork of an empty branch) | `origin.node == null` | every key added | O(n) |
| Empty current | `current.node == null` | every key removed | O(n) |
| Root table with a single entry | the root never collapses | handled as table/table at level 0 | normal |
| Hash collisions | chain of one-slot tables, then a level-13 bucket; bucket order depends on history (`insertBucket` appends) | set comparison, order-independent | O(b_o·b_c); quadratic only for adversarial keys (L33) |
| Empty value `""` vs. absent | an entry with `value_len = 0` exists | added/updated, not "absent" | normal |
| Parent mutates after the fork | the parent's tables only | not visible in `DIFF exp` (correct: net changes of `exp`) | none |
| Parent deleted | the origin keeps the fork version | unchanged results | none; retention per 2.2 |
| Derivative deleted | both roots released, exactly | no longer diffable | release pause (L35) |

## 5. Implementation consequences (for the later phase, not done)

### 5.1 Engine

`Branch.origin: Root`; `createBranch` sets `origin = source.root` and retains twice;
`Engine.init` gives `main` the empty origin (`emptyRoot`, no allocation); `deleteBranch` and `deinit`
release both; `collectRoots` returns 2 × branches. `Engine.diff(name, ctx, onChange)` resolves the
name and calls an internal `Index.diff(branch.origin, branch.root, …)`. The two-root function stays
**internal**: there is no public arbitrary-branch DIFF.

### 5.2 Server

`DIFF branch [LIMIT n]` (section 6) as a command table entry. Two passes under the lock: count up to
n + 1, then emit up to n. The traversal order is deterministic for a fixed state, so pass 2 repeats
pass 1 exactly, and RESP2's array count is known before the items with no staging buffer.

### 5.3 Index

Only the new read-only `diff`. No change to layout, `Stats` (performance-sensitive, L87),
`retain`/`release` or the mutation paths. Counters for benchmarks go in a generated instrumented copy.

### 5.4 Tests that encode the current invariants [F]

These must change if origins are adopted. That is an explicit decision, because it rewrites
documented guarantees:

* "every branch owns exactly one root reference":
  [`branch_test.zig:108-132`](../../src/tests/branch_test.zig#L108-L132);
  [`branch_isolation_test.zig:383`](../../src/tests/branch_isolation_test.zig#L383);
  [`ownership_test.zig:593`](../../src/tests/ownership_test.zig#L593) (`RootRefMismatch`), and
  invariant 3 in [`TESTING.md`](../TESTING.md);
* "a fork regains exclusivity when the parent branch is dropped":
  [`inplace_del_test.zig:863-878`](../../src/tests/inplace_del_test.zig#L863-L878) and
  [`inplace_insert_test.zig:932-945`](../../src/tests/inplace_insert_test.zig#L932-L945) would fail
  by design (2.1);
* still valid: [`inplace_test.zig:82-97`](../../src/tests/inplace_test.zig#L82-L97) (deleting the
  derivative restores the parent), and [`memory_test.zig:183-199`](../../src/tests/memory_test.zig#L183-L199)
  (`checkIndex` passes if origins are counted; `liveBytes` after deleting `main` becomes larger).

New tests then needed: every row of the table in 4, against the model in the ownership fuzz (the
model must also record each branch's fork-point map); origins as frozen witnesses; a replay oracle
(applying `DIFF exp` to the origin reproduces `shapeDigest(current)`); a DIFF changes no
`physicalDigest`, `Stats` or `refs`.

## 6. API and product semantics

**[R] Smallest viable API:** `DIFF branch [LIMIT n]`.

* **Semantics:** the net changes of `branch` since it was created. `added`: absent at the fork, present
  now; `updated`: present in both with different value bytes; `removed`: present at the fork, absent
  now. Unchanged keys are omitted. The parent's later changes are not included.
* **`main`:** its origin is the empty state at startup, so `DIFF main` = every key, `added`. That is
  consistent and costs nothing. The alternative, an error, is an open question.
* **Reply (RESP2):** `[more, [[kind, key], …]]`. `more` is 1 if changes beyond the n reported
  exist. Order is unspecified (hash order).
* **What LIMIT limits:** the number of *reported changes*. A LIMIT is necessary, because the result
  is unbounded (`DIFF main` lists the whole database) and the reply is built whole in memory under
  the global lock, and its peak capacity stays allocated per connection (L93). Stopping the walk at
  the (n + 1)-th change also bounds most of the lock hold. It does not bound work spent in
  no-net-change regions before that point. Reporting a *total* instead of `more` would force a walk
  of the whole divergent region (for `DIFF main`, the whole tree). That is a later option, not v1.
  The default n is an open question; a server constant such as 1,000 is a placeholder.
* **No values in v1.** Values can be 64 MiB. One consequence to note: **the original value of an
  `updated` or `removed` key is not retrievable by any client.** The origin is not addressable, and
  the parent may have moved on. If reviewers need old values, a later `VALUES` option would have to
  return them from the origin.
* **Errors:** as other commands (`ERR branch 'x' does not exist`).
* **Not included:** arbitrary pairs, values, total counts, cursors, resetting or advancing a
  baseline, MERGE.

**Product value, briefly:** the derivative semantics fix the main weakness found in the two-way
study. "What did *my* branch do" no longer mixes in the parent's later writes, and it no longer needs
a manually frozen baseline branch. What DIFF enables is observation of a branch's effect when the
observer is not the writer (code under test, agent tools, review). It remains unvalidated by any user
evidence in the repository. Typical change fractions and the need for values are the questions to
answer first ([`DIFF_RESEARCH.md`](DIFF_RESEARCH.md) section 6).

## 7. Recommendation

* **Model [R]:** `origin_root` per branch, retained at `BRANCH`, released at `DELBRANCH`; `main`'s
  origin is the empty root. No live parent references (wrong semantics, and they break on parent
  deletion). No per-branch copies.
* **Algorithm [R]:** B0, aligned descent with pointer and raw-slot skipping, set comparison for
  buckets, byte comparison of values.
* **Expected complexity:** O(1) for an untouched branch; proportional to the union of the
  derivative's written paths (model: 393x / 50x / 6.8x less work than a full comparison at
  0.1% / 1% / 10% of 1M keys); O(n) for `main` or a full rewrite; O(b²) for adversarial buckets.
  Independent of parent activity.
* **Accepted limitations to document:** cost follows writes, not net changes; the origin pins memory
  when the parent diverges or is deleted (up to one full version per derivative); a deleted parent
  no longer restores in-place writes to its derivatives; DIFF runs under the global lock; original
  values are not retrievable.
* **Next phase [R], for decision:**
  * **7a (prototype and measurement):** generated copies of `trie_index.zig` (adding `diffExp`) and
    of `engine.zig` (adding `origin`), driven by the plan's harness. It measures DIFF cost against
    the model and the naive baselines, the exact retained bytes, and the write impact. Production is
    untouched.
  * **7b:** the engine change, the command, and the test changes of 5.4, only after 7a meets the
    plan's criteria and the open questions below are answered.
  * Nothing of either is started.
* **Do not implement now:** MERGE, arbitrary-branch DIFF, values or totals in the reply, cursors or
  change streams, write-set tracking or mutation history, baseline reset or advance, content digests,
  write-time no-op detection.

## 8. Unresolved questions

1. Do you accept that deleting a parent no longer restores in-place writes to its derivatives, and
   that an origin can pin up to a full old version? The alternative is an opt-in or releasable
   baseline, which is out of scope for v1.
2. `DIFF main`: list everything (empty origin) or reject?
3. Default and maximum `LIMIT`; `more` flag only, or also a total (cost: a full walk of the
   divergent region)?
4. Are original values needed? If so, they can come only from the origin, inside DIFF.
5. Product evidence: one concrete workflow where the observer does not know the write set, and its
   typical k/n and n.
