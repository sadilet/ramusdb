# Phase 7 architecture study: the per-branch net-change ledger (architecture B)

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Research and prototype only. Production code, tests and build files are unchanged, and nothing is
committed. The prototype is a generated copy
(`bench/profile/harness/make_experiment_ledger.py` → `bench/build/profile/netdiff/ledger/`).
Measurements are in
[`BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md), the
comparison with the origin root (architecture A, Phase 7a) in
[`BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md`](BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md), and the
plan and criteria in [`BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md).

Labels: **[F]** verified in code or by exact count; **[Ms]** measured; **[H]** hypothesis;
**[R]** recommendation.

## 1. Why a ledger, and the constraint it must meet

* **The origin root's cost is topological.** It keeps the whole fork version referenced, so tables
  the parent or the child would otherwise own exclusively stay shared, and in-place SET/DEL stops
  applying there. 7a measured up to 1.6x on early writes (parent deleted, parent rewrote, or child
  rewrote then parent writes) and up to 48 MB pinned at 1M keys.
* **A ledger must keep only what a net DIFF needs:** for every key whose current state differs from
  its fork-time state, the fork-time state itself. It must hold no root and no table.

## 2. The fact that makes it possible

**[F]** An entry's reference count does not take part in in-place eligibility. Only tables are
checked, top-down ([`trie_index.zig:385`](../../src/engine/trie_index.zig#L385): "The entry's own
`refs` is irrelevant for eligibility"). A split already relies on entries having several owners
(`other.refs -= 1`, [`:934`](../../src/engine/trie_index.zig#L934)). So holding an extra reference
to an entry keeps its key and value bytes alive, immutable (entries are written once, in `newEntry`),
**without changing any table's ownership**. The ledger stores exactly such references, and nothing
else from the trie.

## 3. Representation options

### Baseline state per key

| Option | Cost | Verdict |
|---|---|---|
| **Retained reference to the fork-time entry** (`?EntryRef`, null = absent at fork) | 8 B + one `refs` increment. While the parent still holds the entry the bytes are shared (0 extra); otherwise the ledger pins exactly that entry (here 92 B) | **chosen** |
| Copy of key and value bytes into ledger storage | a copy of the value on the first write of every key, even when the parent still shares the entry; large values (up to 64 MiB) make it expensive | rejected: duplicates shared bytes |
| Hash of the baseline value | 8 B; detects reverts only probabilistically; cannot back a future old-value output | rejected: inexact |
| Tag bits in the HAMT entries | entries are shared by several branches, so a per-branch tag cannot live in them | not possible |

### The ledger map

| Option | Verdict |
|---|---|
| **`std.StringHashMapUnmanaged(Record)`**, keyed by the baseline entry's own key bytes (no copy) or by a ledger-owned copy when the baseline is absent | **chosen**: O(1) lookup, reserve-then-commit API (section 5), iteration for DIFF |
| A second `TrieIndex` used as a map | cannot hold entry references as values without encoding pointers; it would bring its own refcounting into the ledger |
| A sorted array | O(n) inserts and removals; rejected |
| A per-branch write log | is mutation history, out of scope; it also cannot cancel reverts without a reduction step |

`Record = { baseline: ?EntryRef, kind: added | updated | removed }`, plus the map's metadata. The
kind is stored, so DIFF needs no trie access. A variant that re-classifies by lookup (`diffByGet`)
was measured as well.

## 4. Invariants and reconciliation

* **I1:** a record exists ⇔ the key's current state differs from its fork-time state (absent vs
  present, or different value bytes).
* **I2:** for a key without a record, the current state *is* the fork-time state. This makes lazy
  capture correct. A branch's state for a key changes only through that branch's own writes, so
  before the first such write the current entry is the baseline. **[F]** The parent's later writes
  cannot alter it (branch isolation, the frozen-witness invariant of the ownership fuzz).
* **I3:** a baseline entry is retained by the ledger and never written. A record with a baseline is
  keyed by that entry's own key bytes.
* **I4:** the ledger holds no table and no root, only entries (verified exactly in every check,
  section 7).

| Operation | No record | Record exists (baseline b) |
|---|---|---|
| SET v | current entry c = lookup. If c is present and c.value = v: plain write, no record. Else reserve + (c absent: copy key) → retain c → HAMT write → insert {b: c, kind: c ? updated : added} | HAMT write, then: b present and b.value = v → drop the record (release b); else kind = b ? updated : added |
| DEL | c = lookup; c absent: miss, nothing changes. Else reserve → retain c → HAMT delete → insert {b: c, removed} | HAMT delete; absent → miss; else: b absent (an ADDED key) → drop (free the key copy); b present → kind = removed |

The four example histories reduce as required:
* SET then SET back: the record is dropped.
* Insert then delete: dropped.
* Delete then reinsert the original: dropped.
* Repeated SETs: one record, its kind updated in place.

## 5. Atomicity and OOM: the critical question

**Fallible steps in one ledger write:** the map's capacity reservation (`ensureUnusedCapacity`), the
key copy (ADDED keys only), and the HAMT mutation itself. The HAMT mutation is already atomic: on
`OutOfMemory` nothing changed (tested at every allocation point in the production suite).

**Order:**

```
reserve capacity (fallible)  ->  copy key (fallible)  ->  retain baseline (infallible)
  ->  HAMT write (fallible; on failure: release baseline, free copy - both infallible)
  ->  insert record into the reserved slot (infallible: putAssumeCapacityNoClobber)
```

For a key that already has a record, the HAMT write comes first, and the record update or removal
after it cannot fail.

| Question from the brief | Answer **[F]** (by construction) and evidence **[Ms]** |
|---|---|
| Ledger allocation fails? | It can only fail before the HAMT is touched. The trie, the record set, the refcounts and live bytes are unchanged. What remains is allocator-level: a map whose capacity grew because the reservation succeeded before a later step failed. That is not observable state |
| HAMT succeeds but reconciliation fails? | Cannot happen: reconciliation is infallible (reserved capacity, `fetchRemove`, release, free). The mutant `reserve_after_hamt_write`, which moves the reservation after the HAMT write, was caught by the failure-injection check: state changed by a failed call |
| Ledger updated but HAMT fails? | Cannot happen: the ledger is only written after the HAMT succeeds. The pre-write retain and copy are undone by two `errdefer`s. Mutants that remove either undo were caught (refcount mismatch, leak) |
| Atomic? Rollback? | Yes, with no rollback beyond those two infallible undos. The transaction mechanism is reserve-then-commit; std guarantees that `putAssumeCapacityNoClobber` needs no allocation after `ensureUnusedCapacity(1)` |
| Tested how | 1. A model-based fuzz arms 10% of engine calls with a failure 0-3 allocations ahead (single or sticky). Each failed call must leave physical digests, live bytes, live allocations, root references, branch count and record count unchanged and pass a full check, and no injected failure may be swallowed. 2. An allocation sweep replays fixed scripts with every allocation index failing. 3. 12 / 12 mutants caught (results document) |

Residual atomicity risks:
* **[H]** Correctness relies on `putAssumeCapacityNoClobber` not allocating after a successful
  reservation. That is a documented std contract, but a dependency on it.
* Leaked capacity after failures is bounded by one growth step per failed call. It is reclaimed at
  branch deletion.
* `deleteBranch` and `deinit` free the ledger infallibly.

## 6. Changes the ledger needs outside the engine (documented, not hidden)

The ledger is **not** invasive to the ownership model: no table refcount or eligibility rule
changes. It does need new surface:

1. **Index API:** a lookup that returns the entry handle (`getEntryExp`, a copy of `get`), entry
   key and value accessors, and `retain` / `release` of an entry. `Entry` and its methods are
   private today ([`trie_index.zig:171-189`](../../src/engine/trie_index.zig#L171-L189)). This makes
   "an entry owned outside the trie" a contract of the index.
2. **Verification:** `checkRefcounts` ([`:1452`](../../src/engine/trie_index.zig#L1452)) must accept
   extra owners. Without them, any ledger-held entry is a refcount mismatch and a "leak". `census`
   ([`:1385`](../../src/engine/trie_index.zig#L1385)) does not see ledger-held entries, so memory
   reports need the ledger's share added.
3. **Engine:**
   * `Branch` gains the ledger (its value grows);
   * `Engine.set` / `Engine.del` branch to a `noinline` ledger path for derivatives, so `main`'s path
     keeps one extra test;
   * `deleteBranch` / `deinit` free the ledger;
   * a teardown leak check for ledger bytes (the mutation survey showed it is needed).

By comparison, architecture A needs only the engine change (a second root reference per branch),
but changes the ownership topology. B leaves the topology unchanged but adds index API and
verification surface.

## 7. Expected costs (before measurement)

* **Every write on a derivative:** one map lookup (it hashes the key again; the HAMT hash is not
  shared).
* **First write of a key:** an extra trie lookup for the baseline (it warms the path the write then
  walks), one record insert, and occasional map growth.
* **Revert:** a record removal (tombstone; `available` is restored, so steady churn does not
  allocate).
* **`main`:** nothing but one branch test.
* **Memory per record:** about 33 B of slot (16 B key slice, 16 B record, 1 B metadata) at up to
  80% load. Growth by doubling makes the amortized figure about 41-82 B. Plus a key copy for ADDED
  keys, plus the baseline entry if no other version still holds it.
* **DIFF:** O(net changes): it iterates the map and needs no trie access. Cancelled changes cost
  nothing.

## 8. Measured outcome (added after the benchmarks, 2026-11-30)

Sections 1-7 were written before the main suite and are unchanged. Measured
([results](BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md), [comparison](BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md)):

* **Atomicity design (section 5) [F]:** held under 35,911 injected failures and a 3,418-run sweep.
  The mutation survey found one gap in the *checks*, not in the design: ledger memory needed its own
  teardown leak check.
* **Preserved ownership [F]:** in-place counts equal ctl in every window.
* **Write cost (section 7) [Ms]:** larger than expected. Derivative first writes cost 1.5-1.8x
  (whole-run 1.56x on a fork, 1.73x on first touches), persistently.
* **Container choice [Ms]:** `std.StringHashMapUnmanaged`'s tombstones make revert churn
  pathological (up to 19.6x). The array hash map (B′, swap-remove) fixes that (≤ 1.48x) but not the
  first-touch cost.
* **Memory (section 7) [F]:** 43-71 B per record, depending on where the map is in its growth.
