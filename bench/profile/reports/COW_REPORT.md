# Phase 6.3: where the copy-on-write cost comes from, and how much of it is avoidable

Question: a write while a branch shares structure costs about 500 ns and 1,069 B, against about 150 ns and 92 B
for an unshared write (`BRANCH_REPORT.md`). Why, and can it be reduced materially before anyone touches the
architecture?

**Sections 1-9 are the Phase 6.3 investigation, in which production code (`src/`) was unchanged.** Everything in
them was measured on generated copies of `trie_index.zig` (`harness/make_experiment_cow.py`) with
`harness/cow_profile.zig`; raw records are in `results/cow/`. **Section 10 (Phase 6.3b) is the integration of the
shared-suffix write into the real `Engine.set` and the numbers of the integrated engine; the speedups claimed for
production are the ones in section 10, not the prototype figures of sections 1-9.** Setup as in `BRANCH_REPORT.md`: 1,000,000 keys (16 B key, 64 B value), Apple A18 Pro, Zig 0.17.1
`ReleaseFast`, libc malloc, one thread. "W0" is the number of writes `dev` already received after the fork while
`main` stays alive and untouched; a window of M further writes is then observed.

## 1. Answer

* A shared-path write rebuilds the **whole** path from the root, not only the shared part. At 1M keys that is
  4.6 tables holding 117.6 slots, so every such write copies about 112 slots, takes a reference on each of them
  (100 table and 12 entry reference counts, 112 cold cache lines), allocates 1,064 B in 5.6 blocks, and then
  releases the old version of the path, which for an exclusively owned prefix costs another 32 to 97 release calls
  and 1 to 3 frees.
* Most of that work is **provably unnecessary** once the branch has privatized the upper tables. The root, the
  level-1 and level-2 tables (32 slots each) are private to the branch after the first few thousand writes, but the
  production fallback still copies, retains and releases all of them. Only the **shared suffix** of the path has to
  be copied.
* A prototype that does exactly that (mutate the exclusive prefix in place, path-copy only the shared suffix; no new
  ownership model, no edit tokens, about 35 lines) removes most of the penalty:

| uniform update, 1M keys | production fallback | shared-suffix prototype | unforked in place |
|---|---|---|---|
| first 1,000 writes after the fork | 490 ns, 1,064 B, 5.6 allocs | **317 ns, 458 B, 3.3 allocs** | 155 ns, 92 B, 1 alloc |
| after 10,000 writes | 506 ns, 958 B | **225 ns, 230 B** | 145 ns |
| after 100,000 writes | 371 ns, 570 B | **135 ns, 111 B** | 146 ns |
| after 300,000 writes | 279 ns, 376 B | **134 ns, 100 B** | 152 ns |
| after 1,000,000 writes | 188 ns, 149 B | **157 ns, 94 B** | 165 ns |
| the whole run, 1M writes from the fork | 366 ns, 336 B | **184 ns, 104 B** | 190 ns, 92 B |

  "Production fallback" is the generated copy running the production logic (see section 6 for how it compares with
  the `Engine`); ns are medians of 5, bytes and allocations are exact. Against the unforked write, the penalty
  of the first 1,000 writes falls from 3.2x to 2.0x, and from 100,000 writes on there is none left in the average
  (135 against 146 ns).

  Zipf 0.99: 400 / 376 / 324 / 211 / 171 / 132 ns become 254 / 212 / 175 / 152 / 120 / 118 ns. New-key inserts behave
  alike (508 -> 317 ns at the first window, 254 -> 147 ns at 100k writes).
* Live memory, final tree contents and the other branch are **identical** with and without it (section 6), and the
  prototype passed a differential fuzz test and an exact reference-count audit at 1M keys.
* What it does **not** change: the in-place share of writes (still governed by L79: each table below must be
  copied once), memory growth of a diverged branch, and the first 1,000 to 10,000 writes, which still pay about
  2x because each of them has to privatize 2 to 3 tables.
* Not worth doing, measured or modeled: prefetching the sibling reference counts (no effect), another allocator
  (no distinguishable effect), a smaller fan-out (modeled: an 8-way trie copies 44% of the slots but every GET walks 60%
  more tables).

## 2. What a shared-path SET does today

`Engine.set` calls `Index.trySetInPlace`. It walks down proving `refs == 1` on every table; at the first shared
table it returns `.ineligible` and counts one fallback. The engine then calls the persistent `Index.set`
(`newEntry` + `insertAt`) and `Index.release(old root)`:

1. `insertAt` allocates a new table **at every level of the path** (`allocNode(n)` or `n+1`), recursing before it
   fills the table (the failure-safety rule). It fills it with `copyRetain`: for each of the other slots, an
   increment of the sibling's `refs` (table or entry) and a copy of the pointer.
2. `release(old root)` decrements the old root. If the branch was the only owner of it, the count reaches zero, so
   it releases every slot of that table (one decrement per child, each a different cold cache line, undoing the
   increments of step 1), frees it, and recurses into any child that reaches zero.

Per level, for a write on a fresh fork (the root is shared, so the release cascade is empty), measured as the path
of 20,000 random keys (`R path` records):

| level | tables on path | slots (per table) | table bytes (per table) | slots copied and retained (per write) |
|---|---|---|---|---|
| 0 (root) | 1.000 | 32.0 | 264 | 31 |
| 1 | 1.000 | 32.0 | 264 | 31 |
| 2 | 1.000 | 32.0 | 264 | 31 |
| 3 | 1.000 | 20.1 | 169 | 19 |
| 4 | 0.589 | 2.5 | 28 | 0.9 |
| 5 | 0.030 | 2.0 | 24 | 0.03 |
| sum, weighted by tables on path | **4.62** | **117.6** | **978** + entry 92 = 1,070 | **113** |

The independent model (`model_fanout.py`: random hashes, 32-way compact tables) gives 4.64 tables, 117.6 slots and
978 table bytes, so this is a property of the shape, not of the harness. Exact counts per write (instrumented copy;
columns are per write averaged over the window):

| state | tables built | slots copied | table / entry retains | release calls | allocs | bytes | frees |
|---|---|---|---|---|---|---|---|
| W0 = 0, production fallback | 4.59 | 112.3 | 100.1 / 12.3 | 74.6 | 5.59 | 1,064 | 2.30 |
| W0 = 0, shared suffix | 2.29 | 41.1 | 28.9 / 12.2 | 1.0 | 3.29 | 457 | 0.00 |
| W0 = 100k, production fallback | 2.43 | 54.9 | 48.7 / 6.2 | 56.4 | 3.43 | 570 | 2.00 |
| W0 = 100k, shared suffix | 0.53 | 1.35 | 0.25 / 1.1 | 1.0 | 1.53 | 111 | 0.10 |

(The averages include the writes that are already fully in place, which cost 0 tables.) The writes grouped by `k`,
the number of leading tables of the walked path the branch owns exclusively, show where the waste is. With the
production fallback, a write with `k = 3` at 10k writes builds 4.67 tables, 113 slots, 101 table retains and makes
**97 release calls and 3 frees**: those 97 are the three exclusive prefix tables (1 + 32 + 32 + 32) being taken
apart again, right after they were copied and retained. With the shared-suffix write the same case builds 1.67
tables, 20 slots, 7.6 table retains and 1 release call (`counts.txt`, `k` rows).

## 3. Why it costs what it costs

1. **Path copying is proportional to fan-out x depth.** 32 slots per table over 4.6 levels is 118 slots, 978 B,
   per write. The model: fan-out 4 / 8 / 16 / 32 / 64 copies 40 / 52 / 76 / 118 / 195 slots over 10.9 / 7.4 / 5.7 /
   4.6 / 4.0 tables.
2. **Each copied slot costs a read-modify-write of somebody else's reference count.** A least-squares fit over
   all 24 (distribution, stage, variant) rows of base and suffix gives `ns = 146 + 3.4 x slots copied` (R^2 = 0.968,
   rmse 22 ns; `fit_cow_cost.py`). The allocator calls and the releases are collinear with the copies (a path copy
   produces all of them together); a three-regressor fit gives a negative cost to allocator calls, so this report
   does **not** claim a split between copy, allocation and release. The earlier SET study (`SET_REPORT.md`) found the
   same order: about half of a persistent insert is sibling reference-count traffic.
3. **The upper tables are copied although nobody else sees them.** Privacy by level at W0 = 100,000 uniform
   writes: the root, level 1 and level 2 are private in 100% of the paths, level 3 in 95%, level 4 in only 27%.
   At W0 = 10,000 the root and level 1 are private in 100% and level 2 in 99.8%, level 3 in 26%. From 10,000 writes
   on, the three upper tables (96 of the 118 slots) are private to the branch and are copied anyway.
4. **The old exclusive tables are released by cascade** (section 2), a second pass over the same cold lines.
5. **Timing by path class** (per-write timestamps, grouped by `k`; means, the clock ticks every 41.7 ns so single
   writes are quantized, `bykt.txt`): production fallback 418 ns at `k = 2`, 454-468 ns at `k = 3`, 507-571 ns at
   `k = 4` (a deeper path copies more); shared suffix 282 / 235-255 / 106-151 ns; fully in place about 25-110 ns
   (as large as the clock quantization, so no finer statement). The remaining cost of the suffix write at `k = 3`
   is the copy of one 20-slot table whose 12 entries are cold (about 90 MB of entry headers at 1M keys); at
   `k = 4` it is a 2-slot table.

## 4. Candidates

| candidate | how evaluated | result |
|---|---|---|
| **Shared-suffix write**: walk the exclusive prefix, `insertAt` on the first shared table only, overwrite the parent's slot, drop the parent's reference to the replaced shared child | prototype in a generated copy, timed, counted, fuzzed, audited | 1.5x to 2.8x faster writes in the windows after a fork (1.2x once 94% are in place), 2.3x to 5x fewer bytes, equal memory (sections 1, 6) |
| Write prefetch of the siblings in `copyRetain` | prototype (`exp_prefetch`), every arm | none: 371 vs 369 ns (production logic) and 135 vs 131 ns (suffix) at 100k, 490 vs 522 at 0. The out-of-order core already overlaps the independent increments of a 20-to-32-slot loop |
| Different allocator (`SmpAllocator` instead of libc) | timing arms with `--alloc smp` | none that is distinguishable: production logic 345 vs 371 ns, suffix 158 vs 135 ns at 100k writes (3 vs 5 repetitions) |
| Smaller fan-out (8 or 16 bits per level of 3 or 4) | model, 1M random hashes | copies 52 (8-way) or 76 (16-way) slots instead of 118, but the path is 7.4 / 5.7 tables instead of 4.6, which every GET walks; the shared-suffix write already reaches 1.3 slots at 100k writes. Not implemented, not recommended |
| Retain-free "move" of the siblings when the old version is released at once | analysis | applies only to exclusively owned tables; the shared-suffix write removes those copies altogether, so nothing is left for it to speed up (it stays what `trySetInPlace` already does for the terminal table) |
| Not tried | | edit tokens or removing the per-entry reference count (each would also remove the 12 entry retains per 20-slot table copy, which by the slope of the fit in section 3 would be at most about 40 ns of the 317 ns in the first window; an estimate, not a measurement); privatizing a whole subtree on the first write below it; the same for DEL (section 7) |

## 5. The prototype

`setSharedSuffix` (generated into `trie_index_cow_*.zig`; `Engine.set` would call it when `trySetInPlace`
returned `.ineligible`):

```
if root.refs != 1: return false                 // nothing exclusive above: ordinary fallback
walk down while node.refs == 1, remembering the last exclusive table (parent) and the slot taken
node = first shared table (refs >= 2)
entry   = newEntry(key, value)                  // fallible steps first
new_sub = insertAt(node, level, hash, entry)    // the ordinary persistent copy of the shared suffix
parent.slots[pos] = new_sub                     // from here on nothing can fail
releaseNode(node)                               // shared, so this only decrements
root.len += added
```

Why it is sound: it mutates only tables with `refs == 1` all the way from the root, the same criterion
`trySetInPlace` uses, so nobody else can observe the write; everything below is the unchanged persistent code, which
leaves the old shared tables to their other holders; the replaced child had at least two references, so `release`
cannot free it. Failure atomicity: the entry and the new suffix are built before the parent is touched. It handles
updates, inserts and the split / bucket cases because `insertAt` does.

Two things the prototype does not optimize: it walks the exclusive prefix and hashes the key a second time (after
`trySetInPlace`), which a fused implementation would not; and it is not wired into `Engine`. Both only make the
measured numbers slightly pessimistic.

## 6. Correctness evidence

* `cow_profile selftest` (5 runs of 200,000 operations on the timing copy, 2 runs of 50,000 on the counting copy): two indexes execute the same random sequence of set,
  delete, fork and branch-drop over up to 6 branches, one with the production fallback and one with the prototype.
  Key spaces 300, 3,000 and 40,000; three runs use a hash cut to 10 bits, which forces long chains of one-slot tables
  and hash-exhaustion buckets. After every 97 steps: `shapeDigest` equal for every branch, `checkStructure`, and
  `checkRefcounts` (exact counts, and live bytes equal reachable bytes). At the end every root is released and live
  bytes are zero. All 7 runs passed; in the 200,000-operation runs the prototype handled 83,781 to 105,628 of about 124,000 sets per run
  (the rest had a shared root, or a fully exclusive path, and took the ordinary route).
* At 1M keys, for every stage and both distributions (14 runs, `R audit`): after the window `checkRefcounts` and
  `checkStructure` pass, the shape digest of `dev` is **identical** for the production fallback and the prototype,
  the shape digest of `main` is the same value (`dbca0a07a05e2b5`) in all 14 runs (the write never touched the other
  branch), and live bytes are identical (for example 122,706,496 B at W0 = 100k, 175,970,864 B at W0 = 1M).
* The generated production-logic copy tracks the production engine in structure but not exactly in time: allocations
  and bytes per write are equal to the production `Engine` arm in all 12 stage / distribution cells; the copy is 3% to
  17% faster than the `Engine` arm in 9 cells and 2% to 5% slower in 3 (largest gap: Zipf, W0 = 0, 400 against 484 ns;
  uniform, W0 = 0: 490 against 559 ns). The cause was not investigated (a separately compiled module; code layout and
  inlining are the usual suspects). Therefore every speedup in this report is **suffix against base inside the same
  copy**, which is the conservative reading: against the `Engine` arm the ratios would be larger (382 -> 135 ns at
  W0 = 100,000 uniform instead of 371 -> 135).

Non-regression, by construction and by measurement:

| property | status |
|---|---|
| GET | `get` is not touched; no code path of GET changes |
| exclusive in-place SET/DEL | `setSharedSuffix` runs only after `trySetInPlace` returned `.ineligible`; the in-place code is unchanged. The `solo` arm (no fork) shows 145-165 ns in every run |
| unforked memory | nothing changes unless a table is shared; with a fork, live bytes are identical to the fallback's (above) |
| branch isolation / ownership | the digest of the other branch is constant; fuzz and audit above |

## 7. What it does not fix, and what I did not test

* The first 1,000 to 10,000 writes still cost 1.5x to 2.2x of an in-place write (317 / 273 / 225 ns): each has to
  copy 2 to 3 tables, 41 / 26 / 15 slots on average. That is the privatization cost of this ownership model.
* In-place share and divergence memory follow L79 and L80 unchanged; only the price of the writes that are not in
  place drops. Discarding a branch and fork cost are not touched.
* **DEL** has the same fallback (L62: `delete` + `release` of the old root) and the same waste, but a shared-suffix
  delete must also handle a suffix that collapses into its parent, which shrinks an exclusive table. It was not
  prototyped; the expectation is only that the same trend appears.
* Fixed value size (64 B), 16 B keys, one machine, macOS libc malloc, single thread, no Linux run.

## 8. How far to trust the numbers

* Counts (tables, slots, retains, releases, allocations, bytes, frees) are exact and deterministic: same streams
  and seeds, two builds of the same generated file give the same counts. The instrumented copy's allocator
  behaviour equals the timing copy's (bytes per write agree to the byte in `counts.txt` and `time.txt`).
* Timings: 5 repetitions per cell (3 for inserts, smp, by-class and the 1M-write runs), arms interleaved with the
  order rotating every repetition, medians reported; the min-max range of every cell is in the output of
  `summarize_cow.py`. The spread (max-min over the median) is 12% for the median cell, under 10% in 30 of 72 cells,
  55-57% in three cold or small cells; one Zipf prefetch cell has an outlier of 1,241 ns. The differences claimed
  here (1.5x to 2.8x) are far larger than the spreads, the ones of 3-10% (prefetch, allocator) are not claimed. The
  state before the window is rebuilt identically for every arm.
* The window length grows with the stage (1,000 to 20,000 writes) and the state changes during it, so a cell is a
  mean over a stretch of the recovery curve, not a point.
* The regression in section 3 uses 24 points whose regressors move together; it supports "cost scales with the
  slots copied", nothing finer. "Cold entry headers" as the cause of the 133 ns per 20-slot copy is an inference
  from sizes and from the prefetch result; it was not measured separately.

## 9. Recommendation (done in Phase 6.3b, see section 10)

Implement the shared-suffix write in `Engine.set` as a fused step of the existing walk (one hash, one walk), keep
`tryDeleteInPlace` as is for now, and re-run `branch_bench.sh all` and `index_bench.sh` for the before/after
(including the L79 recovery table). Then decide about DEL separately. Nothing in this study needs a new ownership
model; the larger options in section 4 ("Not tried") would only attack what remains after it.

## 10. Phase 6.3b: the shared-suffix write in the real `Engine.set`

Everything in this section was measured on the **production** `Engine` (`branch_bench.sh`, `index_bench.sh`
build against `src/engine/engine.zig` of the working tree, the baseline against a `git archive` of the previous
commit), not on a generated copy. Same machine, workloads and configuration as `BRANCH_REPORT.md`
(1,000,000 keys, 16 B / 64 B, `ReleaseFast`, libc malloc, Apple A18 Pro, Zig 0.17.1, AC power).

### 10.1 What was changed

* `Engine.set` calls the new `Index.setConsuming` instead of `trySetInPlace` followed by `Index.set` and
  `release`. `setConsuming` is `setInPlace(.write)`: the existing combined walk (one hash, one traversal, the same
  ownership proof, `refs == 1` on every table) with one extra case. When the walk meets the first table with
  `refs > 1` it hands over to `setBelowShared(root, key, value, h, parent, shared, level)`, which builds the entry and
  the new suffix with the unchanged persistent `insertAt` **from that table down, with the hash already computed**,
  and only then overwrites the exclusive parent's slot (or `root.node` when the root table itself is shared), releases
  the replaced shared table (a decrement only, it always has another holder) and updates `root.len`. Nothing above
  the shared table is copied, retained or released; no key is hashed or walked twice.
* The exclusive paths (in-place update, in-place insert, split, bucket append, empty root) are the same code. `mode`
  is `comptime`, so `trySetInPlace` / `tryInsertInPlace` / `tryUpdateInPlace` keep their specializations and can no
  longer reach the new case. `Index.set` (persistent), `release`, `delete`, `tryDeleteInPlace` and `Engine.del` are
  untouched. No change to `Node`, `Slot`, `Entry`, `Root`, reference counting or the ownership rule.
* `setBelowShared` is `noinline`. This was added after measuring a regression of the exclusive hot path (section
  10.5); it is not an optimization of the shared-suffix path.
* Failure atomicity is as in section 5: the entry and the suffix are built (and can fail) before the parent is
  touched; on `error.OutOfMemory` the tree, `root` and every reference count are unchanged. The root-shared case no
  longer takes and releases a root reference around the write (net neutral before; see L86 for the counters).
* Stats: `in_place_fallbacks` keeps its meaning (every write that was not entirely in place, so the benchmark tables
  stay comparable); the new `suffix_writes` counts the ones that overwrote an exclusive parent's slot.

### 10.2 Correctness and safety gates (run on the integrated code, not on the prototype)

| gate | result |
|---|---|
| full suite, `ReleaseSafe` and `Debug` | 267 / 267 (253 before; +14 in `src/tests/suffix_set_test.zig`) |
| ownership audit (`zig build test-ownership`) quick (Debug), regular and stress (ReleaseSafe) | 12 / 12 in each tier, run on the final code (stress: 400 seeds x 40,000 operations plus 100 sweep seeds) |
| snapshot and branch isolation | the existing `branch_isolation_test.zig`; the frozen-branch scenario of `ownership_test.zig` over all five hash configurations (a `physicalDigest` witness: addresses, bitmaps, raw slots and entry bytes of every frozen branch are bit-identical after the write); and `suffix_set_test.zig`, whose cases check the other owner's version bit for bit (`physicalDigest`) and its values |
| refcounts, structure, memory accounting | `checkRefcounts` (exact counts; live bytes equal reachable bytes), `checkStructure` (key placement by re-hashing, canonical collapse, bucket validity, `len`) and `liveBytes` equal to the census, after every directed case and every `check_every` steps of the fuzz; at the end every root is released and live bytes are zero |
| OOM | `suffix_set_test.zig`: for each structural case (update, free slot, split, bucket append, update in a bucket, shared root) the write is failed at every one of its allocations in turn (the deepest case makes 14); after each failure the writer's `physicalDigest`, root node and `len`, live bytes, live allocations, root references and the counters equal their pre-call values, the structure is consistent, and the same write succeeds once memory is available. The engine-level random-failure fuzz and the every-allocation sweep of `ownership_test.zig` also run through the new path |
| differential fuzz incl. forced collisions | `suffix_set_test.zig` runs `setConsuming` against the persistent `set` + `release` it replaced, on two indexes with the same random operations over up to 6 roots (set, delete, branch, drop), comparing shape digests and checking refcounts and structure every few steps, with the default 64-bit hash, a 12-bit hash (deep chains), a 3-bit hash (forced buckets) and collide-all. `ownership_test.zig` does the same at engine level against a reference model with random allocation failures, five hash configurations. One extra run, not kept in the repository: 150 runs of 6,000 to 20,000 operations in the four configurations of `suffix_set_test`, 905,276 suffix writes, no divergence |
| mutation survey | nine deliberately wrong edits of `setBelowShared` and of the walk (`mutation_survey.py`: skipped or doubled `releaseNode`, `root.len` not updated, always `.updated`, no `errdefer` for the entry, parent slot not written, `refs == 2` accepted as exclusive, counter not incremented, shared table released before the suffix is built): all nine make the suite fail (`results/branch/phase63b/mutation_survey.txt`). A tenth edit I first wrote did not compile and is not counted |
| `zig fmt --check src` | clean |

One of the gates needed an adjustment that is not a defect of the engine: with collide-all every key has the same
hash, the tree is one chain, a non-in-place write copies all of it, and an exclusive table can never sit above a
shared one, so the new coverage assertion "at least one suffix write happened" is skipped for that configuration
(L88). "Divergence costs a path per write, not a dataset per write" (`branch_isolation_test.zig`) asserted
`allocated < writes * 1024` and was written against the old waste; it now asserts `<=` and `held_growth <= allocated`
(measured 18,014 B for 100 writes, no frees) (L88).

### 10.3 Benchmark method

* Branch suite: `branch_bench.sh all` for the baseline binary (`base`, the commit before this change) and the
  integrated one (`new`), run four times in the order **new, base, base, new** so that drift over the session
  averages out (`results/branch/phase63b/run_final.sh`). Every run does 5 repetitions per cell; the tables take the
  median over all repetitions of both runs of a side; "runs" gives the min-max of the per-run medians. Each run also
  contains the unforked `base` arm, which executes the code that did not change: it is the control for noise.
* Index level: `index_bench.sh ab update|set|del`, 7 runs, base and new alternating, 100k and 1M keys.
* Raw records: `results/branch/phase63b/{new1,base1,base2,new2}/` (and `summary.md` in each),
  `results/branch/phase63b/compare.md` (made by `compare_branch_ab.py`, every table below), `results/{update,set,del}/phase63b-ab/`.
* The machine was otherwise idle. Timings carry the usual noise of this laptop (spreads of 10% to 50% in single index
  rows, flagged `*` by `summarize_index.py`); counts and bytes are exact and identical across runs.

### 10.4 Results of the integrated engine

**Forked branch, 1M keys, uniform update of existing keys** (`arm=fork`; `forkmain` is the parent writing while the
fork lives and behaves the same; medians; ns per write; bytes allocated per write):

| writes since the fork | base ns | new ns | speedup | base B / allocs | new B / allocs | in place (both) |
|---|---:|---:|---:|---|---|---:|
| 0-100 | 580 | 479 | 1.21x | 1,069 / 5.66 | 612 / 3.93 | 0.0% |
| 100-300 | 519 | 351 | 1.48x | 1,064 / 5.66 | 492 / 3.49 | 0.5% |
| 300-1k | 538 | 346 | 1.55x | 1,062 / 5.62 | 422 / 3.20 | 0.9% |
| 1k-3k | 537 | 300 | 1.79x | 1,047 / 5.55 | 309 / 2.74 | 2.4% |
| 3k-10k | 527 | 261 | 2.02x | 994 / 5.33 | 249 / 2.46 | 7.9% |
| 10k-30k | 522 | 232 | 2.25x | 876 / 4.81 | 200 / 2.15 | 20.1% |
| 30k-100k | 446 | 179 | 2.49x | 674 / 3.91 | 134 / 1.71 | 41.0% |
| 100k-300k | 348 | 148 | 2.35x | 472 / 2.94 | 104 / 1.41 | 61.6% |
| 300k-1M | 247 | 163 | 1.51x | 238 / 1.75 | 96 / 1.15 | 85.2% |
| **whole 1M-write run** | **289** (279-298) | **164** (160-177) | **1.76x** | 336 / 2.23 | 104 / 1.28 | 75.3% |
| first 1,000 writes (weighted mean of the first three rows) | 538 | 360 | 1.49x | | | |

The run-to-run ranges of the per-run medians of a window are 1-10% on the base side and 0-12% on the new side
(`compare.md`); the speedups of 1.5x to 2.5x are far outside them. The unforked arm of the same runs: 158 ns
(153-162) for base and 176 ns (154-209) for new, both 92 B and 1 allocation per write (see 10.5). For the README
chart the new unforked arm is grouped like the fork rows: 181 ns (first 1k writes), 170 ns (10k-30k), 176 ns (whole
run), always 92 B. The new fork rows reach this level from about 30k writes on (179 ns vs 165 ns in that window).

| other workloads, whole 1M-write run | base ns | new ns | speedup | base B / allocs | new B / allocs |
|---|---:|---:|---:|---|---|
| uniform update, **parent** writes (`forkmain`) | 295 | 170 | 1.74x | 336 / 2.23 | 104 / 1.28 |
| Zipf 0.99 update, fork | 190 (184-191) | 127 (120-166) | 1.49x | 219 / 1.64 | 101 / 1.15 |
| Zipf 0.99 update, parent | 189 | 128 | 1.48x | 219 / 1.64 | 101 / 1.15 |
| uniform **insert** of new keys, fork | 262 (258-267) | 171 (163-180) | 1.53x | 344 / 2.75 | 168 / 2.04 |
| uniform insert, parent | 263 | 172 | 1.53x | 344 / 2.75 | 168 / 2.04 |
| after dropping the parent (exclusive again), uniform update | 161 | 183 | 0.88x (noise, 10.5) | 101 / 1.04 | 94 / 1.02 |

Zipf 0.99 by window (fork): 514 -> 450, 411 -> 284, 394 -> 258, 369 -> 226, 335 -> 191, 295 -> 169, 250 -> 150,
210 -> 132, 172 -> 121 ns (1.14x at the first 100 writes, 1.4x to 1.75x afterwards). Uniform insert by window (fork):
641 -> 426, 515 -> 341, 536 -> 337, 546 -> 287, 520 -> 259, 450 -> 234, 347 -> 185, 272 -> 161, 241 -> 170 ns
(1.4x to 2.0x). The in-place share of writes, per window, is **identical** to the base column in every row and
distribution (the shared-suffix write changes what a COW write costs, not how many writes are COW; L79 stays open).

**Index level** (`index_bench.sh ab set`, 7 runs, medians, 100k / 1M keys): insert of a new key on a fork with the
parent alive, 326.6 -> 95.4 ns (0.29x) and 420.3 -> 225.5 ns (0.54x); allocations / frees / bytes per insert
4.23 / 2.20 / 703 -> 2.18 / 0.15 / 168 and 3.79 / 1.83 / 607 -> 2.23 / 0.27 / 209; the parent after branching
325.9 -> 92.3 and 407.1 -> 213.1 ns. The first insert on a fork of a fully shared root is unchanged, as it must be
(the root table is shared, so the suffix is the whole path): 215.4 -> 211.6 and 472.1 -> 469.0 ns, 5.05 / 5.64
allocations.

**Memory and reclamation** (exact): index live bytes after every checkpoint, uniform and Zipf, update and insert,
are **byte-for-byte equal** to the base (`new/base = 1.0000` in every row; for example 175,229,528 B after 1M uniform
updates, 134,492,572 B for Zipf; the census equals the live bytes in every row). Discarding a diverged branch frees
the same number of blocks and bytes (25,940 / 2,810,672 B after 10k writes, 184,385 / 15,748,080 B after 100k,
911,247 / 70,418,992 B after 1M), `back_to_base = 1` everywhere; the time is 2.4 / 13.1 / 58.2 ms against 2.4 / 15.0 /
62.5 ms (dev) and 2.9 / 14.2 / 57.4 ms against 2.9 / 14.2 / 57.1 ms (main), i.e. equal within noise. Many branches
(`branches` and `branches-parent`, K = 1, 10, 100 forks writing W = 100, 1k, 10k keys): the index growth of every one of
the 333 memory-pass steps per file is equal to the base (`d_idx`, exact), and the mean allocations per write fall
from 5.41-5.65 to 2.60-3.91 (for example K = 1, W = 10k: 5.41 -> 2.60; K = 100, W = 1k: 5.62 -> 3.30). The timing
columns of these files were not compared.

**Exclusive operations and GET** (index level, 100k / 1M keys, medians of 7, base -> new; `*` = spread above 10%):

| operation | 100k | 1M |
|---|---|---|
| GET existing (`Engine.get`), `set` harness | 23.0 -> 22.6 ns | 48.7 -> 50.4 ns* |
| GET existing, `del` harness | 24.4 -> 23.8 ns* | 40.4 -> 39.5 ns* |
| GET miss (traversal) | 20.3 -> 19.9 ns | 37.4 -> 36.6 ns* |
| exclusive INSERT (`Engine.set`) | 96.9 -> 88.5 ns* | 156.6 -> 155.6 ns* |
| INSERT after dropping the fork (exclusive again) | 90.0 -> 89.7 ns* | 172.9 -> 169.7 ns* |
| exclusive UPDATE (`Engine.set`), `set` harness | 90.0 -> 88.7 ns | 111.9 -> 129.3 ns* |
| exclusive UPDATE, `del` harness | 93.0 -> 84.7 ns* | 120.4 -> 104.7 ns* |
| exclusive UPDATE, `update` harness | 53.1 -> 52.5 ns* | 149.2 -> 136.8 ns* |
| DEL miss / exclusive hit (10% batch) / drain | 38.2 -> 37.8 / 113.8 -> 111.8 / 123.5 -> 119.0 ns* | 61.7 -> 63.3 / 151.7 -> 149.8 / 250.0 -> 253.0 ns* |
| DEL on a fork: first per fork / sustained (10% batch) | 232.6 -> 235.0 / 376.3 -> 374.6 ns* | 484.2 -> 505.9 / 533.0 -> 538.5 ns |
| allocations, frees, bytes per exclusive operation | identical in every row | identical in every row |

DEL is not touched, and its numbers are within 0.94x to 1.04x everywhere. The exclusive insert, GET, miss and DEL
rows are equal within the noise. Only the exclusive UPDATE at 1M keys needs a closer look.

### 10.5 The one place where the integration cost something: code generation of the exclusive hot path

The first complete set of runs of the integrated code (no `noinline`) showed, at 1M keys, for the exclusive UPDATE
through `Engine.set` in the `set` harness, 102.7 -> 161.1 ns (7 runs; base 101-124 in every run, new either 100-102
or 161-184), and 107.9 -> 158.4 ns in a repeat with 15 runs. The tree there is built by plain `Engine.set` on one branch,
so `setBelowShared` never runs in that row: the same operations execute on the same data. I therefore tested whether
the *presence* of the call, not its use, was the cause, with a control binary `ctl` (the same source with the
suffix call made unreachable by `if (false and mode == .write)`), then a binary with `setBelowShared` out of line
(`new` below), 15 runs each, order rotated, `index_bench`'s `set` harness at 1M keys (`results/phase63b-controls/`):

| exclusive `Engine.set` UPDATE, 1M keys, median (min-max) of 15 runs | base | integrated, inlined suffix | control (suffix unreachable) | integrated, `noinline` |
|---|---:|---:|---:|---:|
| experiment 1 (`rot3`) | 126.4 (102-206) | 171.2 (103-310) | 118.9 (91-313) | - |
| experiment 2 (`rot4`) | 126.0 (108-153) | 164.8 (108-268) | - | **131.2** (118-218) |

Reading: with `setBelowShared` inlined into `setInPlace(.write)` the hot path of the exclusive update was about 30%
slower in most runs (a bimodal result: in 4 of 15 and 2 of 15 runs it stayed at the base speed, in the others it did not); the
control with the call removed matches the base; out of line the path is within 4% of the base in the same kind of
experiment. The exact mechanism (register allocation or code size of the inlined body) was not investigated; the
decision rests on the controlled comparison. The `noinline` costs nothing measurable on the forked path:
index-level sustained insert on a fork 418.6 -> 222.9 ns with it, 418.6 -> 229.2 ns without it.

What remains after the fix, stated without rounding in the integration's favor: pooling every measurement of the
final binary of this row at 1M keys (`set` ab 7+7, `del` ab 7+7, `rot4` 15+15 runs; 29 per side), base 119.1 ns
(interquartile 113-127), new 129.3 ns (119-135), ratio **1.09**; per experiment 1.16, 0.87 and 1.04. The
interquartile ranges overlap and the sign changes between experiments, so I do not claim a regression and do not
claim equality: a cost of up to about 10% (about 10 ns) on an in-place update at 1M keys cannot be excluded. At 100k
keys the same row is 0.99x and 0.91x. The unforked arm of the branch suite shows the same picture (158 ns base,
176 ns new; per repetition new was 154-188 ns in one of the two runs and 174-209 ns in the other, base 153-162 ns in
both): a process-level mode, not a per-write cost. Two untouched harness rows
(`tryUpdateInPlace`, `trySetInPlace`) are 15-23% slower in `new`, `inl` and `ctl` than in `base` in these
experiments (for instance 93.8 base, 110.5 new, 110.5 control), which indicates that part of the shift between the
two builds is code layout or a harness-level effect, not the integrated logic. Recorded as L87.

### 10.6 Against the prototype

The prototype's figures (sections 1 and 5) were obtained on a generated copy, with a baseline that is itself that
copy's logic; they are **not** the claim for production. The integrated engine reproduces most of them:

| uniform update, 1M keys, fork | prototype (generated copy) | integrated `Engine` |
|---|---|---|
| first 1,000 writes | 490 -> 317 ns (1.55x), 1,064 -> 458 B | 538 -> 360 ns (1.49x), 1,063 -> 455 B |
| around 10k-30k writes | 506 -> 225 ns (2.25x), 958 -> 230 B | 522 -> 232 ns (2.25x), 876 -> 200 B |
| 100k writes | 371 -> 135 ns (2.75x), 570 -> 111 B | 100k-300k window: 348 -> 148 ns (2.35x), 472 -> 104 B |
| late (300k-1M writes) | 279 -> 134 ns (2.1x) at 300k | 247 -> 163 ns (1.51x) |
| whole 1M-write run | 366 -> 184 ns (1.99x), 336 -> 104 B | 289 -> 164 ns (1.76x), 336 -> 104 B |

The windows are not defined identically in the two experiments (stage + window against windows counted from the
fork), the baselines differ (a generated copy against the commit before), and the integrated unforked write is
about 158-176 ns here against 190 ns there; so the comparison is by order of magnitude: about 85-90% of the
prototype's speedup in the average, the same bytes per write to the byte, and the same allocation counts.

### 10.7 What was not done in this phase

DEL is unchanged (L83 stays open). The in-place share of writes and so the L79 recovery curve are unchanged by
design. `cow_profile` was not re-run; its `prod` arm now measures the integrated engine and the generated
`suffix` arm would duplicate it. No Linux or other allocator run. The server-level (RESP2, network) benchmark was not
re-run: a forked branch is not a case that benchmark exercises.

### 10.8 Verdict against the acceptance criteria

| criterion | result |
|---|---|
| correctness and ownership invariants | passed (10.2) |
| a substantial part of the prototype's improvement | yes: 1.76x on the whole 1M run, 2.0x to 2.5x in the middle windows, bytes per write equal to the prototype's |
| GET and exclusive SET: no meaningful regression | GET, miss, exclusive insert and all DEL rows equal within noise; exclusive UPDATE at 1M keys: no regression shown, a cost of up to ~10% not excluded (10.5); a measured 30% regression of the first version was found and removed |
| no new architectural complexity beyond the shared-suffix logic | one new function (`setBelowShared`, 18 lines), one comptime mode, one counter; no new ownership concept |
| reproducible enough | the forked-path gains are 5-10x the run-to-run spread in every window; the residual exclusive-UPDATE question is stated as open |

**Recommendation: adopt.** Do not take the residual exclusive-UPDATE uncertainty as settled: if it matters, repeat
that one row with more runs on another machine before building anything on it. DEL (L83) and the first-writes
privatization cost (L84) are the next candidates but are outside this phase.

## Reproduce

```sh
bench/profile/cow_bench.sh build
bench/profile/cow_bench.sh all bench/profile/results/cow/run3          # about 5 minutes, 1M keys
python3 bench/profile/summarize_cow.py bench/profile/results/cow/run3/time.txt
python3 bench/profile/fit_cow_cost.py bench/profile/results/cow/run3/counts.txt bench/profile/results/cow/run3/time.txt
python3 bench/profile/model_fanout.py
```
