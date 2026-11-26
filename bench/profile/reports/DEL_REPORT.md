# Investigation: DEL performance

> Tooling note: the scripts named in this report were consolidated afterwards (`server_bench.py`, `index_bench.sh`,
> `summarize_index.py`, `tools/`); the table "Old script names" in `bench/profile/README.md` maps old to new. The method
> described here is unchanged. Raw results moved to `bench/profile/results/<op>/<study>/`.

Investigation only. **No DEL optimization was implemented and `src/` was not changed.**
Measured on the tree after the exclusive-path in-place UPDATE (`7de1d8a`), Apple A18 Pro
(2P+4E), Zig 0.17.1, ReleaseFast, macOS, libc malloc via `init.gpa` (L57).

Revision 2. The first version of this report contained errors that were found and fixed
in review; see section 9.

Reproduce:

```
# index / engine level (3 process runs per size are kept in results/del/investigation/)
zig build-exe -OReleaseFast --dep engine -Mroot=bench/profile/del_profile.zig \
  -Mengine=src/engine/engine.zig --name del_profile -femit-bin=bench/build/profile/del_profile
./bench/build/profile/del_profile 100000      # also 1000, 10000, 1000000
# structural counts (instrumented copy, counts only)
sh bench/profile/run.sh build && bench/build/profile/update_profile counts
# server level (needs bench/build/rbench and bench/build/ramus-del-opt = ReleaseFast build)
zig build -Doptimize=ReleaseFast -p bench/build/ramus-del-opt
python3 bench/profile/del_server_compare.py compare 1000000 3
python3 bench/profile/del_server_compare.py compare 3000000 3
python3 bench/profile/del_server_compare.py sample  3000000
```

Raw data: `bench/profile/results/del/investigation/del-index-<n>-run<1..3>.txt`, `del-index-{1000,10000}.txt`,
`counts-after-inplace.txt`, `server-del-compare-k{1000000,3000000}.json`,
`server-del-c8.sample.txt` (+ `.summary.json`).

---

## 1. Current DEL execution path

```
client DEL key
  -> server: parse RESP/inline, then the command runs under the one global mutex (L40/L59)
  -> commands.cmdDel
       Engine.del(branch, key)
         branches.getPtr(branch)                         (hash lookup, ~ns)
         new = Index.delete(old_root, key)               non-consuming, persistent
         existed = new.len != old.len
         Index.release(old_root)                         frees what only `old` owned
         branch.root = new
       -> RESP integer :0 / :1
```

`Index.delete` -> `removeAt` (recursive):

| Situation | Action | Allocation |
|---|---|---|
| key absent (bit unset or key differs) | `.not_found`; `delete` does `retain(root)` and returns the same root; `Engine.del` then `release`s the old handle (net refcount 0) | none |
| entry slot matches | `withoutSlot`: table with `n-1` slots, `copyRetain` of every survivor | 1 table |
| `n == 1` | `.empty`, subtree vanishes (parent drops the slot) | none |
| `n == 2`, non-root, sibling is an entry | `.entry`: collapse into the parent (canonical form) | none |
| child returned `.node` | `replaceSlot`: copy of this table (`n` slots), every other slot `copyRetain`ed | 1 table / level |
| child returned `.entry` | `replaceSlot` + `retainEntry` (or collapse further up) | 1 table |
| bucket (hash exhausted) | same three outcomes in `removeBucket` | 0-1 |

After the new root is built, `release(old_root)` walks the superseded path: each table that
drops to `refs == 0` releases all its slots (siblings: decrement only) and is freed; the
removed entry is freed.

**Why UPDATE's fast path does not apply:** a hit always changes a table's slot count or
bitmap (and may collapse levels). Tables are allocated with exactly `popcount(bits)` slots
(`Node.byteSize`), so removing a slot needs a different-size block, not a pointer swap.

---

## 2. Methodology

### Index / engine level (`del_profile.zig`)

* 16 B keys, 64 B values (rbench "small"), 100k and 1M keys (also 1k, 10k as a depth trend).
* **DEL hit, exclusive:** delete a fixed *distinct* 10% of the keys (ids 0,10,20,...),
  median of 7 timed batches; only the deleted keys are re-SET between batches so tree size and
  depth stay stable. Allocation counts come from a separate, delete-only window.
* **DEL miss:** keys that were never inserted; 0 allocations expected.
* **Fully shared root:** `B = d` fresh forks of `main` are created (all share the root), then
  *one* DEL on each; only the DEL loop is timed. `B` equals the exclusive batch size so the
  number of distinct keys (cache footprint) is the same. Timing a single op with one
  timestamp pair is not used (the clock ticks in ~42 ns steps).
* **Sustained on a fork:** one fork receives the whole 10% batch (top tables become private,
  lower ones stay shared with `main`).
* **Cost split:** `Index.delete` for the batch with the old roots kept alive, then the
  releases. **Valid only where build+release ~ inline** (see 3.2).
* **Lower bound:** lookup + one small-table alloc/free + entry alloc/free through the same
  allocator (what an ownership-aware DEL would still have to pay at minimum).
* **3 separate process runs** per size; the table shows the median of the three
  per-run medians and the spread.

### Server level (`del_server_compare.py`)

* `rbench --workload del`, c=1 and c=8, P=16, fresh server per run, loopback.
* **Ramus and Redis in the same script, alternating order each repetition**, same rbench
  settings (warm-up 1 s, separate warm-up key range, then every prepopulated key is deleted
  once, in scrambled order). Redis uses `bench/conf/redis.conf` (no persistence).
* 3 repetitions at **1,000,000** keys (windows ~0.7-1.4 s, ends on the key budget) and at
  **3,000,000** keys (windows ~2-5 s).
* Caveat that applies to every DEL run: the tree *shrinks* from N keys to 0 during the
  window, so the figure is an average over a changing tree size (and `del` always ends by
  key budget, L51).
* Lock contention: macOS `sample` (1 ms) of `ramusdb-server` in the middle of the c=8 DEL
  window; the capture is checked to contain only `cmdDel` frames (a first attempt landed in
  the population phase and was discarded).

---

## 3. Results

### 3.1 Index level (3 runs; median of per-run medians; spread = max-min / median)

| Operation | 100k keys | 1M keys |
|---|---|---|
| GET hit | 18.5 ns (13%) | 36.1 ns (12%) |
| UPDATE exclusive, in place | 71.2 ns (2%) | 85.8 ns (20%, one noisy run) |
| DEL miss | 34.6 ns (12%) | 60.6 ns (3%) |
| **DEL hit, exclusive (`Engine.del`)** | **393 ns** (5%) | **675 ns** (3%) |
| DEL hit, exclusive (`Index.delete`+`release`) | 392 ns (3%) | 648 ns (5%) |
| DEL hit, fully shared root (1 DEL per fork) | 189 ns (1%) | 448 ns (5%) |
| DEL hit, sustained on a fork | 343 ns (4%) | 605 ns (4%) |
| DEL + re-SET same key (pair) | 471 ns (11%) | 602 ns (10%) |
| **Lower bound for an ownership-aware DEL** | **65 ns** (4%) | **106 ns** (5%) |

Depth trend (only 2 runs each at 1k and 10k, with batches of just 100 and 1000 ops, so these
are **indicative only**: two runs gave 160-212 ns at 1k keys and 255-368 ns at 10k): exclusive
DEL rises with tree size, 393 ns at 100k and 675 ns at 1M. Cost grows with depth and, above
100k, with cache misses. Do not quote the small-size values as measurements.

`Engine.del` equals `Index.delete + release` within noise: the branch lookup is not a cost
center. Exclusive DEL is **5.5x (100k) to 7.9x (1M) an in-place UPDATE** and
**~11x a miss** (393/34.6 and 675/60.6). A miss is a GET plus one retain/release pair and allocates nothing.

### 3.2 Where the exclusive-DEL time goes

Structural counts per DEL hit (instrumented copy; re-run on this tree, identical to the
first run; the copy allocates exactly like production, checked at 1.5 M / 6.9 M allocations):

| Per DEL hit | 100k keys | 1M keys |
|---|---|---|
| tables entered (path depth) | 4.03 | 4.62 |
| **tables allocated (nodes copied)** | **3.78** | **4.23** |
| slots copied and retained | 93.8 | 112.0 |
| refcount increments (tables / entries) | 86.4 / 7.6 | 100.1 / 12.2 |
| release calls (tables / entries) | 90.5 / 8.6 | 104.8 / 13.2 |
| allocator calls (alloc / free) | 3.78 / 5.03 | 4.23 / 5.62 |
| bytes allocated / freed | 805 / 909 | 959 / 1065 |

(Production `Stats` windows reproduce 3.781 / 5.031 / 805 / 909 and 4.229 / 5.623 / 959 /
1065 exactly.) Allocations per hit are ~0.25 below the depth because about a quarter of hits
collapse a level (canonical form); that is the only saving over a plain path copy.

Time split, **100k keys** (the only size where the split is valid):

| | ns/op | share |
|---|---|---|
| build the new path (`Index.delete`, nothing freed) | 196 | 47% |
| release the superseded path (counts above) | 222 | 53% |
| sum | 418 | vs 392 inline: consistent (+7%) |
| cross-check: first DEL on a fully shared root (builds, frees nothing) | 189 | matches the build part |

So at 100k roughly **half of an exclusive DEL is releasing the old path**, which a shared
DEL does not pay (it only drops the root `2 -> 1`; `frees/op = 0`).

At **1M keys the deferred-release split is invalid**: 438 + 484 = 922 ns against 675 inline
(+37%), because holding 100k old paths alive before releasing them destroys the cache
locality the inline loop has. The reliable 1M evidence is the matched pair: shared first
DEL **448 ns** (build, no frees) versus exclusive **675 ns**, i.e. the release/free part is
~225 ns (**~33%**) and **building the new path is ~67%**. At 1M the build is memory-bound:
~112 sibling headers (refcount cache lines) are touched per DEL and most miss the cache
(~1.5 ns each at 100k, ~3-4 ns each at 1M, matching the L58 analysis).

Allocator share is not re-measured here (L57: ~29% of a COW write on this machine; the
`sample` below shows ~41% of index+allocator samples in malloc/free for DEL).

### 3.3 Shared roots and branches

* The first DEL on a fork is **cheaper than exclusive DEL** (189 vs 393 ns at 100k; 448 vs
  675 ns at 1M) because nothing is freed: the fork's new path is built and the old, shared
  path stays alive for `main`. The freeing cost is paid later by `deleteBranch`
  (204 ns/fork at 100k, 432 ns at 1M for one private path).
* A fork that keeps deleting (sustained) pays 343 / 605 ns: top tables are private after the
  first few ops, lower ones still shared, so frees/op is 3.03 / 3.70 instead of 5.03 / 5.62.
* There is no branch-sharing case where DEL is as cheap as UPDATE; every DEL hit allocates
  3.8-4.2 tables.

### 3.4 Server level (Ramus vs Redis, same script, alternating order, 3 reps)

| Keys | c | Ramus ops/s (median, range) | Redis ops/s (median, range) | Ramus/Redis |
|---|---|---|---|---|
| 1,000,000 | 1 | 736k (734-738k) | 839k (817-841k) | **0.88** |
| 1,000,000 | 8 | 706k (693-730k) | 1,498k (1,494-1,516k) | **0.47** |
| 3,000,000 | 1 | 608k (607-615k) | 807k (741-812k) | **0.75** |
| 3,000,000 | 8 | 566k (566-594k) | 1,391k (1,223-1,403k) | **0.41** |

p50/p99 (3M keys, c=8): Ramus 150 us / 1.1 ms, Redis 84 us / 180-325 us.

* Ramus does **not scale with clients**: c=8 is 4-7% *below* c=1.
* The gap to Redis **grows with dataset size** (0.88 -> 0.75 at c=1), the same direction as
  the index-level cost (393 -> 675 ns).
* Ramus' c=1 ops/s at 1M keys is lower than an earlier two-run figure (750k) for the same
  build; the earlier figure came from a 2 s warm-up / 5 s window setting and must not be
  mixed with these. Compare only within this table.

### 3.5 Index versus server, and lock contention

c=1, 1M keys: 736k ops/s = 1,359 ns per DEL end to end; Redis 1,192 ns. The index part is
393 ns (100k, full tree) to 675 ns (1M, full tree); the tree shrinks during the window so
the real average is somewhat lower. The rest (parse, reply, syscalls, mutex) is the same
code path as for UPDATE.

c=8, 3M keys, `sample` in the DEL window (server CPU 102%):

| Share of connection-thread time | |
|---|---|
| parked in `__ulock_wait2` (waiting for the command mutex) | **75.5%** |
| `__recvmsg` (waiting for the client) | 11.6% |
| `__sendmsg` | 2.9% |
| index + allocator compute | 9.1% (~**0.5 core**, about half of the server's CPU) |

Inside the compute: `replaceSlot` 291, `releaseNode` 226, `withoutSlot` 77, `removeAt` 47 samples
(trie 59%), malloc/free family 439 (41%).
For UPDATE (L59, before the in-place fix) the same measurement was 62% parked; DEL is
worse because its critical section is ~5-8x longer. So the **mutex is the reason c=8 does
not scale, and the length of the DEL critical section (build + release, ~95 sibling
retains and ~90 releases under the lock) is what is being serialized**. The mutex itself
is not to be touched in this track.

---

## 4. Bottlenecks, ranked by measured share

1. **Refcount/copy traffic of a path copy** (build): ~94-112 `copyRetain`s into 3.8-4.2 new
   tables. 47% of an exclusive DEL at 100k, ~67% at 1M (memory bound).
2. **Releasing the superseded path**: ~90-105 `releaseNode` + 5 frees. 53% at 100k, ~33%
   at 1M. Only exists on exclusive paths.
3. **Allocator** (inside both of the above): 3.8-4.2 allocs + 5.0-5.6 frees per DEL, ~41% of
   the sampled index+allocator time.
4. **Global mutex hold time** (server): 75.5% of connection-thread time parked at c=8;
   throughput does not scale. A consequence of 1-3, not an independent cost.
5. Not a cost center: branch lookup, hash (1.3 ns), RESP parse/format, miss path (35-61 ns).

---

## 5. Optimization hypotheses (not implemented), ranked

| # | Idea | Evidence for the estimate | Expected impact | Risk |
|---|---|---|---|---|
| **1** | **Ownership-aware exclusive-path DEL** in `Engine.del` (consuming; `Index.delete` stays persistent). Requires `refs == 1` on the whole root-to-leaf path (same check as UPDATE). Only the **leaf-holding table changes shape**: build one `n-1` table by *moving* the survivors (no `copyRetain`), free the old table *without* releasing its slots, overwrite the parent's slot pointer in place, release the removed entry. Upper tables keep their shape unless the leaf collapses (then the same move/collapse logic propagates up). Fall back to today's path whenever any node is shared. | Removes both the build refcount traffic (~94-112 retains) and the release traversal (~90-105). Lower bound measured: **65 ns (100k) / 106 ns (1M)** versus 393 / 675 ns now. A realistic implementation with some extra work (collapse, bucket, bookkeeping) is likely 1.5-2x the lower bound, i.e. ~100-130 ns / ~160-210 ns: **~3-4x at index level**. Server: UPDATE's index saving of ~350 ns bought +25% at c=1 and +103% at c=8; DEL's saving would be larger (~270-500 ns), so expect **roughly +25-45% at c=1 and 1.5-2x at c=8**, still bounded by the mutex (estimates, not measurements). | **Medium-high.** Shape-changing; collapse chains, buckets (hash exhaustion), OOM atomicity (the new leaf table must be allocated *before* any slot is moved or freed), `Stats`/`checkRefcounts` exactness, and the "move without double-release" discipline are all easy to get wrong. Needs the same test matrix as `inplace_test.zig` plus collapse/bucket cases. |
| 2 | Shrink tables in place (spare capacity or allocator shrink) so exclusive DEL needs no table allocation. | Would approach the UPDATE class (~70 ns), but only ~25-40 ns better than #1's lower bound. | Small extra gain over #1. | **High**: breaks the "table size == popcount" invariant that `free`, `Stats`, `census` and `checkRefcounts` rely on; touches layout. Not worth it before #1 is measured. |
| 3 | Edit-token / transient ownership for insert and delete. | Would also speed insert (562 ns class). | Largest scope. | **High**; redesigns the ownership model (out of scope per constraints). |
| 4 | Avoid `retain` + `release` of the same root on a miss in `Engine.del`. | Miss costs 35-61 ns total. | A few ns. | Low; not related to the Redis gap. |
| 5 | Cheaper locking / sharded or reader-writer lock. | 75.5% of time parked at c=8. | Large for c>1. | Out of scope; re-measure after #1, because #1 shrinks what is held under the lock. |

---

## 6. Recommended next implementation task

**Implement hypothesis #1 as a separate task, mirroring the UPDATE port:**

* `Index.tryDeleteInPlace(root, key) !DeleteResult` (`done_removed`, `done_absent`?,
  `ineligible`), consuming semantics, documented next to `tryUpdateInPlace`;
  `Index.delete` unchanged.
* Eligibility: `refs == 1` on every table from the root to the leaf-holding table; any
  doubt -> fall back to `delete` + `release`.
* Allocate the replacement leaf table (or decide collapse) **before** mutating anything;
  on OOM the tree must be untouched.
* `Engine.del` tries it first and keeps the `existed` contract (`len` bookkeeping now has
  to be explicit because the root is mutated, not replaced).
* Tests: exclusive hit, miss, shared/forked fallback, branch isolation after the first DEL
  on a fork, collapse of 1 and of several levels, bucket cases (hash collisions via
  `hash_fn`), root becoming empty, OOM at every allocation point
  (`checkAllAllocationFailures`), refcount exactness (`checkRefcounts`), randomized
  multi-branch model, shutdown with several roots.
* Measure with exactly this report's methodology (10% distinct batches, 3 process runs,
  matched fork batches, Ramus vs Redis interleaved) before claiming anything.

Do not start spare-capacity layouts (#2) or locking changes first.

---

## 7. Caveats and limits of this evidence

* Server DEL windows end on the key budget (1M: 0.7-1.4 s; 3M: 2-5 s) and run over a
  shrinking tree (L51). Within one table the numbers are comparable, across tables (1M vs
  3M) the tree-size effect is mixed in on purpose.
* Index-level numbers are for full trees with 10% batches; the server sees all sizes down to
  empty, so server DEL is somewhat cheaper per op than the full-tree index figure.
* The 1M deferred-release split is invalid (3.2); only the matched shared-vs-exclusive pair
  is used for the 1M split.
* Hypothesis impact estimates in section 5 are extrapolations from a lower bound and from
  the UPDATE experience, not measurements.
* macOS libc malloc (L57); a Linux `smp_allocator` build changes absolute ns, not the counts.
* `counts-after-inplace.txt` labels its UPDATE column "UPDATE" but it is the COW
  `Index.set` path (the harness calls the Index directly); production UPDATE is now in place.
* `sample` interval is 1 ms and groups with fewer than 5 samples are dropped, so
  "index + allocator 9.1%" is a floor and the 0.5-core figure is approximate.
* Insert is untouched and still COW (separate task).

---

## 8. Files

| Path | Role |
|---|---|
| `bench/profile/del_profile.zig` | index/engine DEL harness (investigation tool) |
| `bench/profile/del_server_compare.py` | interleaved Ramus-vs-Redis DEL runs and the contention sample |
| `bench/profile/results/del/investigation/del-index-*.txt` | raw index runs |
| `bench/profile/results/update/inplace-ab/counts-after-inplace.txt` | structural counts, current tree |
| `bench/profile/results/del/investigation/server-del-*` | raw server runs, sample and summaries |
| `bench/profile/reports/DEL_REPORT.md` | this report |

---

## 9. Corrections to the first version of this report

| Item | First version | Now |
|---|---|---|
| Ramus vs Redis | Compared new Ramus runs against *old* Redis numbers from `bench/results/mini-demo` (different warm-up/window) and concluded "c=1 near parity, c=8 -46%". | Same script, alternating order, 3 reps: **0.88x / 0.47x at 1M keys, 0.75x / 0.41x at 3M**. The c=1 "parity" claim was wrong. |
| Shared-root DEL | Single-op timestamps (quantized to ~42 ns), 2000 samples, cache-hot: 208 / 375 ns. | Batch of `B = d` forks, matched key count: **189 / 448 ns**. The 1M number was off by 40% because of cache warmth. |
| "Release cascade is a large part" | An inference. | Measured: ~53% (100k) and ~33% (1M); the 1M deferred split is documented as invalid. |
| "c=1 = c=8 so the mutex dominates" | Inferred. | Measured: 75.5% of connection-thread time in `__ulock_wait2` at c=8. A first sample that landed in the population phase was detected and discarded. |
| "~150-250 ns after optimization" | Guess. | Replaced by a measured lower bound (65 / 106 ns) and a stated 1.5-2x extrapolation. |
| `.gitignore` | `results/` (added in the UPDATE commit) matches *any* directory named `results`, silently ignoring new files in `bench/profile/results/` (and any new file in `bench/results/`). | Anchored to `/results/`. |
| Index-run counts | 2 runs, one with a methodology problem (tree emptied mid-run, found and fixed earlier). | 3 clean process runs per size. |
