# SET (new-key INSERT) performance investigation

> Tooling note: the scripts named in this report were consolidated afterwards (`server_bench.py`, `index_bench.sh`,
> `summarize_index.py`, `tools/`); the table "Old script names" in `bench/profile/README.md` maps old to new. The method
> described here is unchanged. Raw results moved to `bench/profile/results/<op>/<study>/`.

Investigation only. No production source was changed (`find src -newer bench/profile/make_instrumented_set.py`
is empty; `src/` still carries only the earlier, uncommitted in-place DEL work). No optimization was implemented.

Environment (all sections): Apple A18 Pro (2 performance + 4 efficiency cores), 8 GB, macOS 26.6 (Darwin 25.6.0),
Zig 0.17.1, `ReleaseFast`, libc malloc (macOS xzone malloc) for both Ramus and Redis 8.12.0 (`malloc=libc`).
Source: HEAD `7de1d8a` plus the uncommitted in-place DEL change; the server binary is
`bench/build/ramus-del-inplace` (the SET code path is identical to HEAD: a new key never takes an in-place path).
Keys 16 B, values 64 B (the rbench "small" profile). All numbers are from one session, nothing else running.

---

## 0. Summary

* A new-key SET is **always a full persistent path copy**, even on a branch that exclusively owns the whole path.
  `Engine.set` first runs `tryUpdateInPlace`, which hashes the key, walks to the insertion point and returns
  `ineligible`; then `Index.set` + `release(old root)`.
* Cost (index level, ReleaseFast, 5 process runs, median of run medians):
  **436 ns at 100k keys, 702 ns at 1M** (`Index.set`+`release`: 417 / 658). An in-place UPDATE is 84 ns at 100k,
  so an insert is **5.2x** an UPDATE there. Per insert at 100k / 1M: 5.06 / 5.66 allocator calls, 3.83 / 4.26 frees,
  915 / 1075 bytes allocated, 94 / 113 slots copied and retained, 91 / 105 table release calls.
* Where the time goes (measured, section 5): **about half is sibling refcount traffic** (an experiment copy that
  moves siblings instead of retain/release: 389 -> 170 ns at 100k, 620 -> 300 ns at 1M), **25-33% is the allocator**
  (a lock-free freelist allocator: 417 -> 313 ns at 100k, 658 -> 539 ns at 1M), the failed update probe is 4-6%,
  hashing is under 1%. Every one of the ~113 siblings is retained and then released again: net effect zero.
* **Exclusivity does not make insert cheaper today, and sharing does not make it dearer** (fork, sustained fork,
  parent after branching, after dropping the fork: all within about 5% of the exclusive cost; a fork's first SET is
  cheaper only because nothing is freed).
* Server (rbench `set`, P=16, Ramus vs Redis, alternating order, 10 repetitions, growing a 1M-key tree):
  **Ramus 593k ops/s at c=1 (0.86x Redis) and 602k at c=8 (0.49x)**. c=8 equals c=1: 69.8% of connection-thread time
  is parked on the command mutex, index+allocator work is 8.7%. In the same session in-place UPDATE reaches 865k (c=1)
  and 1.09M (c=8); in-place DEL 918k and 1.02M.
* Why insertion differs from UPDATE and DEL: it **grows** a table (60-78% of inserts add a slot to the terminal
  table, 22-39% split an occupied slot into a new pair table), so with the exact-size layout it can never be
  allocation-free. The floor of an ownership-aware insert is **2 allocations** (new terminal table + entry; 3+ on
  splits), against 5.66 now. Modelled lower bound: **52 ns (100k), 100 ns (1M)**, 8x / 6.6x below today.
* **Recommended next step** (section 9): an ownership-aware `Index.tryInsertInPlace` with the same
  read-only-plan / infallible-apply design as `tryDeleteInPlace`. No layout change, no spare capacity, no locking
  change needed. Ceiling at the server: insert converges to UPDATE-like throughput.

---

## 1. Current SET (INSERT) execution path

```
client RESP bytes
  Server.serveConnection (src/server/server.zig)          read into buffer
    Server.execute: Io.Mutex lock  ----------------------  global command mutex, held for everything below
      Connection.process (connection.zig:104)              resp.parse -> args
        commands.execute -> cmdSet (commands.zig:98)       engine.set(session.current(), key, value), write "+OK"
          Engine.set (engine.zig:118)
            branches.getPtr(name)                           branch -> *Branch { root }
            Index.tryUpdateInPlace(b.root, key, value)      hash key, walk while refs==1, stop at a free slot or a
                                                            different-key entry: stats.in_place_fallbacks++, .ineligible
            Index.set(b.root, key, value)                   persistent (trie_index.zig:315)
              newEntry(key, value)                          alloc 12 + 16 + 64 = 92 B, copy key and value
              hash_fn(seed, key)                            Wyhash, 64 bits
              insertAt(root.node, level 0, h, entry)        recursion, one level = 5 hash bits (fragment)
                free slot at this level   -> allocNode(n+1); copyRetain(src before pos); slot = entry; copyRetain(rest)
                slot holds another entry  -> allocNode(n); makePair(level+1, other, other_hash, entry, h)
                                             (rehashes the existing key; chains tables while fragments collide)
                slot holds a table        -> allocNode(n); recurse; copyRetain(all other slots)
                level 13 (hash exhausted) -> insertBucket (never reached in these runs: 0.0%)
              root.len + 1; stats.root_refs_acquired++
            Index.release(b.root)                           releaseNode cascade on the OLD root
              refs-- ; refs == 0 -> for every slot: releaseEntry / releaseNode(child) ; freeNode
              (the ~4 old path tables die; each of their ~113 slots is released: siblings go 2 -> 1)
            b.root = new_root                               ownership transfer of the root reference
    Server.execute: unlock; reply written (sendmsg)
```

Structure, counted: table = `Node{refs:u32, bits:u32}` + `popcount(bits)` 8-byte tagged slots (exact size, no spare
capacity); entry = `{refs, key_len, value_len}` 12 B + key + value; 5 hash bits per level, buckets at level 13.
A table's `refs` counts parent slots plus Root holders. Persistent `set` allocates every table of the path, copies
(and retains) every sibling slot, and the later `release` of the old root drops them again. Allocation failure is
safe by construction (each level allocates first, recurses, then fills; references are taken last), and the global
mutex serializes everything.

The four cases the task asks to keep apart:

| Case | What happens today |
|---|---|
| (1) UPDATE of an existing key | `tryUpdateInPlace` succeeds on an exclusive path: 1 allocation (new entry), no path copy. Not part of this report except as reference. |
| (2) INSERT of a new key | `tryUpdateInPlace` returns `ineligible` (free slot or different key found) -> persistent path copy. |
| (3) INSERT with shared roots/branches | Same persistent path copy; the old path is not freed (siblings and the old tables stay alive for the other branch), only the root `refs` drops. |
| (4) INSERT on an exclusively owned branch | Identical code path to (2); the old path tables are freed by `release`. Exclusivity is not exploited. |

---

## 2. Methodology

Tools (all in `bench/profile/`, production untouched):

* `set_profile.zig`: harness linking `engine` (production, **all timing**), `inst` (generated counter copy, **counts
  only**) and `mv` (generated experiment copy, **move model only**).
* `make_instrumented_set.py`: counter copy of `trie_index.zig` (12 base counters + 5 insert counters, anchored
  patches that must match exactly once). The harness checks that the copy allocates exactly like production
  (allocs, bytes, frees, freed bytes, live bytes: `YES` in every table of `results/set/investigation/counts.txt`).
* `make_experiment_move.py`: experiment copy where `retainNode`/`retainEntry` do nothing and `releaseNode` frees the
  table without releasing its slots: the exact bookkeeping of "the exclusively owned old table's slots are
  transferred to the new table". Valid only when every path table has `refs == 1` (true in the exclusive runs).

**Insertion is separated from setup and is always a new key.** The tree holds exactly n keys (ids `0..n`). A rep
inserts a batch of b = max(n/10, 10) keys whose ids were never used before in the process (each rep takes a fresh id
range), times only that loop, then deletes the batch untimed with the in-place DEL so the tree returns to exactly n
keys (same depth and fan-out every rep). Checks, enforced in the code: `dbsize` grows by exactly b after every timed
batch (else the run aborts with `NotAllNewKeys`), the tree is exactly n after restore, `ins_same_key == 0` in the
counts, and `inplace_updates 0 / update_fallbacks = ops` in the Engine row. Rep 0 is discarded. Reps: 100-2001
depending on n (n=1M: 10 reps of 100k inserts). Each size is run in 5 separate processes; the table shows the median of
the run medians and the spread (max-min)/median over runs. **Spread above 10% is marked `*` and treated as noisy.**
Sizes are run in rotation inside each repetition to spread drift.

Scenarios (columns of section 3): exclusive `Engine.set`; persistent `Index.set`+`release`; the same split into
"`set` only, old roots kept alive" and "`release` of the superseded roots"; insert with a fully shared root (b forks,
one new-key SET each, forks dropped untimed); sustained insertion on a fork with the parent alive; insertion on the
parent after branching (fork alive); insertion on the parent after dropping the fork (exclusivity regained); GET
miss/GET hit/UPDATE on the same tree as context; and a modelled lower bound (section 4.3).

Server level (`set_server.py`, same methodology as `del_server_inplace.py`): rbench, P=16, c=1 and c=8, fresh server
per run, loopback, Redis with `bench/conf/redis.conf`, **target order alternates every repetition**. `rbench --workload
set` always uses ids never used before (that is the INSERT path; it cannot be UPDATE), so the tree **grows** during the
measured window; this is documented, not hidden. Scenarios:

| Scenario | Tree before | Inserts in window | Tree after |
|---|---|---|---|
| `grow-empty` | 0 | 2,000,000 | ~2M (warm-up keys: rbench default) |
| `grow-100k` | 100,000 (separate rbench populate, run-id `pre`) | 300,000 | 400k |
| `grow-1m` | 1,000,000 (same) | 1,000,000 | 2M |
| `update-1m` (reference) | 1,000,000 | UPDATE of existing keys, 10 s | 1M |
| `del-1m` (reference) | 1,000,000 | DEL of every key | 1M -> 0 |

The growing workload is **not** compared against UPDATE as if they were the same workload: UPDATE/DEL are references in
the same session with their own tree sizes, and section 7 reasons about them per operation.

---

## 3. Results, index/engine level

### 3.1 Insertion time (ns per insert, median of 5 process runs, spread over runs in brackets, `*` = noisy)

| Scenario | 0 keys | 100 | 1,000 | 10,000 | 100,000 | 1,000,000 |
|---|---|---|---|---|---|---|
| **INSERT exclusive, `Engine.set`** | 62.5 `*` | 158 `*` | 245 `*` | 253.5 (6%) | **436.0 (4%)** | **702.3 (3%)** |
| INSERT exclusive, `Index.set`+`release` | 58.4 `*` | 150 `*` | 228 `*` | 246.2 (7%) | 417.3 (3%) | 658.3 (2%) |
| `Index.set` only (old roots kept alive) | 37.5 `*` | 79.2 `*` | 124 `*` | 138 `*` | 190.9 (3%) | 441.4 (6%) (invalid split, see 3.3) |
| `release` of the superseded roots | 16.7 `*` | 70.9 `*` | 103 `*` | 140 `*` | 220.0 (3%) | 470.7 (3%) (invalid split) |
| INSERT, fully shared root (1 SET per fork) | 33.3 `*` | 83.3 `*` | 115.0 (7%) | 142.4 (9%) | 199.8 (6%) | 460.0 (7%) |
| INSERT sustained on a fork (parent alive) | 58.4 `*` | 138 `*` | 208 (8%) | 245.5 `*` | 412.9 (4%) | 685.1 (3%) |
| INSERT on the parent after branching | 66.7 `*` | 142 `*` | 212 (8%) | 246.0 (9%) | 414.1 (4%) | 671.0 (4%) |
| INSERT after dropping the fork (exclusive again) | 120.9 `*` | 188 `*` | 263 (8%) | 276.5 (9%) | 436.3 (4%) | 736.5 (2%) |
| *Modelled lower bound of an in-place insert* | 33.3 `*` | 41.6 `*` | 45.0 (7%) | 41.5 (8%) | 52.3 (9%) | 99.8 (5%) |
| context: GET hit | - | 13.7 `*` | 19.0 `*` | 17.8 `*` | 21.3 (6%) | 53.0 `*` (16%) |
| context: GET miss (fresh key, traversal only) | - | 7.2 `*` | 13.4 `*` | 13.8 `*` | 18.7 `*` (12%) | 35.9 (7%) |
| context: UPDATE exclusive, in place | - | 37.1 `*` | 49.2 `*` | 66.4 (8%) | 84.3 (5%) | 192.0 `*` (59%, noisy) |

Not reliable: everything at 0, 100 and 1,000 keys (batches of 10-100 operations, spreads 12-93%; only the exact counts of
section 4 are given for those sizes), the UPDATE and GET cells at 1M, the `SPLIT` rows at 1M. Insertion cost grows
with the tree: 253 -> 436 -> 702 ns for 10k -> 100k -> 1M (time per insert grows 1.6x from 100k to 1M while counted
work grows 1.2x; hardware counters are unavailable, so the remainder is attributed to cache misses by inference only,
L65).

Growth from empty (the dataset setup, one `Engine.set` pass, 5 runs at 1M): ids 0-100: 340 `*`, 100-1k: 249 `*`,
1k-10k: 289 `*`, 10k-100k: 410 ns (10%), 100k-1M: 556 ns (2%) per insert, 5.41 allocs and 4.10 frees per insert in the
last window. (Context only: this is an average over growth, not a fixed-size cost.)

### 3.2 What the rows say

* **Engine vs Index**: `Engine.set` is 19 ns (100k, +4.5%) and 44 ns (1M, +6.7%) above `Index.set`+`release`. That is
  the failed `tryUpdateInPlace` probe: a second hash and a second walk to the insertion point (the `sample` profile
  attributes 3.4% / 6.6% of the insert to `tryUpdateInPlace`; the timing difference and the profile agree).
* **Shared vs exclusive**: the first SET on a fork (200 / 460 ns) is cheaper than the exclusive insert (417 / 658)
  because nothing is freed; its allocation count is identical (5.05 / 5.64). Once a fork keeps writing (sustained) or
  the parent writes after branching, the top tables are private again and the cost returns to the exclusive level
  (413 / 685 and 414 / 671). After dropping the fork, the parent is back at exclusive cost (436 / 737, within about 5%).
  There is no sharing case in which an insert is cheap.
* **Allocation per insert is constant across scenarios** (5.05 / 5.66 alloc calls); only the frees differ (0 for the
  first SET on a fork, 3.03 / 3.71 sustained, 3.83 / 4.26 exclusive).

### 3.3 Release cascade and the validity of the build/release split

At 100k the split is consistent: `set` only 191 + `release` 220 = 411 ns against 417 inline, so about **54% of a
persistent insert is the release cascade** (47% build). At 1M the split is **invalid** (441 + 471 = 912 against 658 inline,
+39%: holding 100k old paths alive destroys the cache locality the inline loop has). The reliable 1M evidence is the
matched shared-root insert (460 ns, builds the path, frees nothing) against the exclusive insert minus the probe:
(702 - 44) - 460 = 198 ns, **~28-30% release cascade** (the `sample` profile says 41%: see section 5; the two methods
disagree by about 12 points at 1M and I report the range).

### 3.4 Allocator ablation (same harness, 3 process runs; persistent rows are the inline measurement)

| ns per insert | libc 100k | smp 100k | fast 100k | libc 1M | smp 1M | fast 1M |
|---|---|---|---|---|---|---|
| INSERT `Engine.set` | 436.0 | 341.2 (3%) | 326.3 (2%) | 702.3 | 597.2 (0.1%) | 567.7 (1%) |
| INSERT `Index.set`+`release` | 417.3 | 335.5 (4%) | 312.9 (2%) | 658.3 | 561.6 (2%) | 538.5 (3%) |
| INSERT fully shared root | 199.8 | 207.7 | 199.3 | 460.0 | 535.8 | 530.5 |
| lower-bound model | 52.3 | 32.8 | 27.4 `*` | 99.8 | 72.5 `*` | 66.9 |

`smp` = `std.heap.smp_allocator`; `fast` = a single-threaded, lock-free size-class freelist (no locking at all, an estimate
of the cheapest plausible allocator; it also never returns memory). The allocator is worth **-25% (100k) and -18% to
-19% (1M)** of the inline insert. The shared-root rows do not improve (at 1M they are slower with `smp`/`fast`: 536 / 531 vs 460 ns, not explained: that loop
never frees, so every allocation is fresh memory), so the inline saving is a free+reuse effect, not a raw malloc speed effect.
Micro-costs (`set_profile micro`, 3 runs): Wyhash of a 16 B key **1-2 ns**; 64 B table alloc+fill 8-9 ns and free
8-9 ns; 92 B entry alloc+copy 8-9 ns and free 8-10 ns when 500k blocks are kept live; an alloc+free pair on a hot
block 19-20 ns.

### 3.5 Sibling refcount traffic: the "move" model

Same tree, same keys, alternating batches in one process, production persistent insert vs the move-model copy (tables
rebuilt exactly as today; siblings moved, no retain, no cascade release; the tree stays valid because the old
exclusively owned table gives its slot references to the new one):

| ns per insert | production | move model | refcount-traffic share |
|---|---|---|---|
| 10,000 keys (5 runs) | 242.5 (8%) | 138.3 (9%) | 43% |
| **100,000 keys** (5 runs) | **388.9 (8%)** | **169.5 (5%)** | **56%** |
| **1,000,000 keys** (5 runs) | **620.3 (6%)** | **300.0 (17%)** | **52%** (runs 2-5: 296-301 ns, 51-54%; run 1: 347 ns, 43%) |
| 100,000, `fast` allocator (3 runs) | 301.8 (4%) | 157.6 (4%) | 48% |
| 1,000,000, `fast` allocator (3 runs) | 535.4 (2%) | 337.9 `*` (19%, inconclusive) | 37% (not reliable) |
| 1,000 keys | 211.7 `*` (78%) | 105.0 `*` (77%) | 50% (not reliable) |

Removing only the sibling refcount traffic, with every table of the path still rebuilt and the same 5.7 allocations,
roughly halves an insert. (The first run after a build is slow in both columns at n=1000 and 1M, which is what drives
those spreads.) The 100k production value here (389) differs from section 3.1 (417) because it comes from a different
process with alternating batches; ratios inside one table are what is compared.

---

## 4. Structural costs per insertion (instrumented copy, exact counts, not timings)

`set_profile counts`: tree of exactly n keys, 2,000-100,000 fresh-key inserts per size, averages per insert. The copy
allocates exactly like production (checked per run). `results/set/investigation/counts.txt` has the full output (three tables:
`Index.set`+`release`, shared root, and `Engine.set` = probe + set + release).

### 4.1 Exclusive insert (`Index.set` + `release(old)`)

| Per insert | n=0 | 100 | 1,000 | 10,000 | 100,000 | 1,000,000 |
|---|---|---|---|---|---|---|
| tables entered (path depth) | 1.00 | 1.82 | 2.25 | 3.04 | 3.81 | 4.25 |
| **tables allocated (created)** | 1.00 | 2.06 | 2.68 | 3.27 | **4.05** | **4.65** |
| entries allocated | 1 | 1 | 1 | 1 | 1 | 1 |
| slots in allocated tables | 1 | 35 | 54 | 74 | 98.5 | 117.6 |
| **slots copied and retained** | 0 | 32.7 | 50.6 | 70.3 | **94.2** | **112.6** |
| refcount `++` on tables / on entries | 0 / 0 | 25.4 / 7.6 | 38.9 / 12.1 | 63.2 / 7.3 | 87.2 / 7.2 | 100.7 / 12.3 |
| release calls on tables / on entries | 0 / 0 | 27.2 / 7.6 | 41.1 / 12.1 | 66.2 / 7.3 | 91.0 / 7.2 | 104.9 / 12.3 |
| **allocator alloc calls** | 2.00 | 3.06 | 3.68 | 4.27 | **5.05** | **5.65** |
| allocator free calls | 0 | 1.82 | 2.25 | 3.04 | 3.81 | 4.25 |
| requested bytes allocated / freed | 108 / 0 | 389 / 285 | 543 / 436 | 708 / 604 | 912 / 809 | 1070 / 964 |
| hash calls (`Index.set`) | 1.00 | 1.24 | 1.41 | 1.22 | 1.23 | 1.39 |
| hash calls with the `Engine.set` probe | 1.00 | 2.24 | 2.41 | 2.22 | 2.23 | 2.39 |
| share landing in a free slot (table +1 slot) | 100% | 76% | 59% | 78% | 77% | 61% |
| avg slots of that table before | 0 | 4.4 | 12.4 | 7.9 | 4.9 | 12.8 |
| share that splits an occupied slot (`makePair`) | 0% | 24% | 41% | 22% | 23% | 39% |
| `makePair` calls per insert | 0 | 0.25 | 0.42 | 0.23 | 0.23 | 0.40 |
| share reaching a hash-exhausted bucket | 0% | 0% | 0% | 0% | 0% | 0% |
| overwrites (must be 0) | 0 | 0 | 0 | 0 | 0 | 0 |

Path depth at 100k: 3 tables 19%, 4 tables 81%; at 1M: 4 tables 75%, 5 tables 25%. Allocations per insert at 100k: 4
(4.6%), 5 (86%), 6 (8.8%); at 1M: 5 (38.6%), 6 (58%), 7 (2.9%).

Reading it:

* **Tables traversed vs created**: an insert enters 3.8-4.3 tables (100k-1M) and creates 4.05-4.65: every table on the path
  is rebuilt, plus 0.23-0.40 extra tables from splits (`makePair`).
* **Sibling traffic**: 94-113 slots are copied and each one is **retained** (refcount `++` on a different cache line),
  and the old path release then **decrements the same 91-105 tables and 7-12 entries again**. The net effect on every
  sibling is zero; only the 4 old path tables actually die.
* **Allocations**: 5.05-5.65 per insert, 912-1070 bytes requested, of which 809-964 are freed again at once. The net
  heap growth is only 103-106 bytes per insert (92 B entry + 8 B slot + split tables); the rest is churn.
* **Hashing**: 1.2-1.4 hashes per `Index.set` (the extra 0.2-0.4 are the rehash of the existing key in splits), 2.2-2.4
  per `Engine.set` (the probe hashes once more). At 1-2 ns per 16 B Wyhash this is under 1% of the insert (the `sample`
  profile: 0.9-1.0%).
* **Collision handling**: no insert reached a hash-exhausted bucket (0.0% at every size); the only "collision handling"
  is the fragment-level split by `makePair` (22-39% of inserts), which also chains tables when fragments collide
  (0.23-0.40 `makePair` calls, so chains beyond one table are rare).
* **Free-slot insert vs split**: 59-78% grow the terminal table by one slot (a new table of n+1 slots; its old
  average size is 4.4-12.8); 22-41% split an occupied slot into a new 2-slot pair table, which leaves the terminal table
  at the same size.

### 4.2 Shared root (first SET on a fork) and `Engine.set`

The shared-root table is identical except that all release counts and frees are 0 (same 5.05 / 5.64 allocations, same
912 / 1070 bytes allocated, same 94 / 113 retains). The `Engine.set` table equals 4.1 except for the extra hash. So the
shared case does **all of the build cost and none of the release cost**.

### 4.3 Modelled lower bound of an in-place insert (hypothetical, not an implementation)

Built in the harness from the same allocator and the real traversal: a miss walk of the fresh key (`engine.get`), one new
64-byte table with a 56-byte copy, one 92-byte entry with key and value copied, and freeing the previous table. Result:
**52 ns (100k), 100 ns (1M)**, with 3 table-class + entry allocations replaced by 2. The model understates a real
implementation by about 15-30 ns: the real terminal table averages 5-13 slots (not 7) and the extra pair table of a split
(22-39% of inserts) is not modelled (L65).

---

## 5. Bottlenecks, measured

All shares are of the exclusive `Engine.set` insert unless stated; the method is named for each.

| Category | 100k | 1M | Method |
|---|---|---|---|
| **Sibling refcount traffic** (retain in build + release cascade) | **~56%** (389 -> 170 ns) | **~52%** (620 -> 300 ns) | move-model experiment, 5 runs; consistent with the profile: 90% of `insertAt` self time is in the `copyRetain` lines (`insertAt` 24% / 35.5% of the insert) and `releaseNode` self is 33% / 25.6% |
| **Release cascade** (`releaseNode` + its frees) | **50%** (`sample` 33.2% + free side 16.0% = 49.2%) | 28-30% (timing) or 41% (`sample` 25.6% + 15.1%) | deferred-release split (valid at 100k); shared-root pairing at 1M; `sample` of `engine.set` |
| **Allocator** (malloc side + free side + bzero) | **~33%** `sample`; **-25%** with a freelist allocator | ~28-31% `sample`; **-18%** with a freelist allocator | `sample` self samples (17.4% malloc + 16.0% free + 3.2% mem* at 100k; 12.9% + 15.1% + 2.6% at 1M); allocator ablation |
| HAMT traversal (read-only walk to the insertion point) | 18.7 ns GET miss (**~4%**) | 35.9 ns (**~5%**) | GET-miss row; the walk is done twice in `Engine.set` (probe + `insertAt`) |
| Failed `tryUpdateInPlace` probe (second hash + walk) | 19 ns (**~4%**; `sample` 3.4%) | 44 ns (**~6%**; `sample` 6.6%) | `Engine.set` minus `Index.set`+`release`; `sample` |
| Hashing | **<1%** (1-2 ns x 2.2) | **<1%** | micro-benchmark and `sample` (0.9-1.0%) |
| Structural table copying (memcpy of slots) | within `insertAt`; `mem*` 3.2% | 2.6% | `sample`; cannot be separated from the retain traffic (same loop) |
| Entry construction (alloc + 92 B copy) | ~8-9 ns allocate + copy (**~2%**) | same | micro-benchmark |
| Global mutex serialization | see section 6: **69.8%** of connection-thread time at c=8; irrelevant at c=1 | | `sample` of the live server |
| TCP / protocol | c=1: recv 46.7% + send 19.2% + parse/format 3.2% of connection-thread time | | `sample` of the live server |

The two refcount rows are not additive with the release row (they overlap: the release cascade is mostly refcount
traffic). The picture: **the insert is dominated by work that cancels itself out** (113 retains followed by ~117 releases,
5.7 allocator calls of which 4.3 are frees of the tables that just got replaced), with cache misses on the sibling
headers making it worse as the tree grows (the same ~113 sibling headers are touched twice per insert).

`sample` (1 ms) of the isolated insert loop, `engine.set` frames only, self samples (`results/set/investigation/sample-loop-*.txt`,
split by `sample_split.py`, `sample_lines.py`, `sample_alloc_free.py`):

| | 100k (3,742 samples) | 1M (3,827 samples) |
|---|---|---|
| `insertAt` (build, copyRetain inlined) | 24.2% | 35.5% |
| `releaseNode` (cascade, excl. its frees) | 33.2% | 25.6% |
| malloc side / free side / mem* | 17.4% / 16.0% / 3.2% | 12.9% / 15.1% / 2.6% |
| `tryUpdateInPlace` (probe) | 3.4% | 6.6% |
| hash / `mem.eql` / other | 1.0% / 0.5% / 1.0% | 0.9% / 0.3% / 0.3% |

Within `insertAt` at 1M, 41.4% of self samples are on line 755 and 29.6% on line 757 (both `copyRetain` of the siblings
around the new slot in the already-occupied-slot branch), 5.5% and 5.2% on the two `copyRetain` lines of the free-slot
branch, 7.6% on the slot store; allocation and traversal are small.

---

## 6. Server level (TCP), Ramus vs Redis

rbench, P=16, fresh server per run, loopback, alternating target order, 10 repetitions for `grow-empty` and `grow-1m`
(two matrices of 5, pooled), 5 for the rest; median ops/s, spread = (max-min)/median, `*` = above 10%, median p50/p99
latency and median measured window. Ramus build: `ramus-del-inplace` (ReleaseFast).

| Scenario | c | Ramus ops/s | Redis ops/s | Ramus/Redis | Ramus p50 / p99 | Redis p50 / p99 | window |
|---|---|---|---|---|---|---|---|
| `grow-empty` (0 -> ~2M) | 1 | 592,778 (25% `*`) | 672,286 (18% `*`) | 0.88 | 26 / 55 us | 23 / 48 us | 3.4 s |
| `grow-empty` | 8 | 590,791 (17% `*`) | 1,167,501 (51% `*`) | 0.51 | 155 / 1004 us | 106 / 236 us | 3.4 / 1.7 s |
| `grow-100k` (100k -> 400k) | 1 | 750,013 (3%) | 691,326 (3%) | 1.08 | 19 / 80 us | 20 / 84 us | 0.40 s |
| `grow-100k` | 8 | 777,063 (8%) | 1,254,039 (11% `*`) | 0.62 | 121 / 725 us | 91 / 299 us | 0.39 / 0.24 s |
| **`grow-1m` (1M -> 2M)** | 1 | **593,234 (10%)** | 687,490 (43% `*`, one 435k outlier) | **0.86** | 25 / 60 us | 22 / 52 us | 1.7 s |
| **`grow-1m`** | 8 | **601,737 (9%)** | 1,216,497 (18% `*`) | **0.49** | 150 / 973 us | 100 / 247 us | 1.7 / 0.8 s |
| reference `update-1m` | 1 | 864,770 (7%) | 673,832 (10%) | 1.28 | 17 / 35 us | 22 / 41 us | 10 s |
| reference `update-1m` | 8 | 1,089,426 (16% `*`) | 1,153,021 (6%) | 0.94 | 83 / 498 us | 109 / 200 us | 10 s |
| reference `del-1m` | 1 | 917,533 (8%) | 793,731 (15% `*`) | 1.16 | 16 / 43 us | 19 / 46 us | 1.1 s |
| reference `del-1m` | 8 | 1,016,594 (3%) | 1,421,092 (15% `*`) | 0.72 | 95 / 522 us | 83 / 215 us | 1.0 / 0.7 s |

* **c=1**: Ramus inserts at 0.86-0.88x of Redis on the two large growing workloads (and 1.08x at the small 100k tree,
  where the window is only 0.4 s and the tree is small). The two matrices of five disagree by 6%: `grow-1m` c=1 was 624k
  (9% spread) in the first and 587k (4%) in the second; the pooled median of 593k (10% spread) is what is reported, and
  the Ramus/Redis ratio was 0.87 in both.
* **c=8**: Ramus does **not scale** (591-602k at c=8 vs 593k at c=1 on `grow-empty`/`grow-1m`); Redis scales to 1.17-1.25M. Ramus/Redis falls to
  0.49-0.62.
* Windows of `grow-100k` (0.4 s) and `grow-1m` (1.7 s) end when the key budget is spent (L51) and are short; the
  `grow-100k` numbers are low-variance but short-lived and should not be extrapolated.
* Redis spreads are inflated by a few outlier runs (e.g. 435k among ten `grow-1m` c=1 runs); medians are not.

### 6.1 Live-server `sample` under a new-key SET load (preload 1M, then ~5M budget, sample 4 s into the window)

| Share of connection-thread time | c=8 (8 connection threads, server CPU 107%, 563k ops/s) | c=1 (1 thread, server CPU 68%, 540k ops/s) |
|---|---|---|
| parked on the command mutex (`__ulock_wait2`) | **69.8%** | 0% |
| `__recvmsg` (waiting for the client) | 17.9% | **46.7%** |
| `__sendmsg` | 2.3% | 19.2% |
| index + allocator compute | **8.7%** (~0.7 core serialized) | **30.9%** |
| parse / format / dispatch | 1.4% | 3.2% |

(Idle pool threads and the accept thread are excluded: they would otherwise show up as "contention".) At c=8 the mutex
serializes a critical section that is dominated by the insert; the whole server uses about one core. This is the same
mechanism as for UPDATE (L59: 62% before the fix) and DEL (75.5%). **The mutex is not touched in this track.**
At c=1, index+allocator compute is 31% of the thread (about 570 ns of the ~1,850 ns per insert at the sampled rate):
roughly what the index level predicts for a tree that is growing from 1M to ~4M keys.

### 6.2 Index versus server (closing the loop)

c=1, `grow-1m`: 593k ops/s = 1,686 ns per insert end to end. In-place UPDATE c=1: 865k = 1,156 ns. The difference,
**530 ns**, matches the index-level difference between an insert (658-702 ns at 1M) and an UPDATE (about 190 ns at 1M,
`*`-noisy; 85 ns at 100k): 470-510 ns. The rest of the per-operation time (RESP parse, reply, syscalls) is the same code
path for both. So **the entire server-level gap between insert and update at c=1 is explained by the index cost**.

---

## 7. Comparison with the UPDATE and DEL investigations

Same methodology (fresh-key batches with untimed restore, medians of process runs, spread reported, same instrumented-copy
approach, same interleaved Ramus/Redis server runs, P=16, c=1 and 8).

| | UPDATE (before in-place) | DEL (before in-place) | **INSERT, today** | UPDATE in place | DEL in place |
|---|---|---|---|---|---|
| ns, 100k keys | 413 | 393 | **417-436** | 71-84 | 91 |
| ns, 1M keys | 690 | 675 | **658-702** | 86-192 `*` | 163 |
| alloc calls / insert, 100k / 1M | 5.05 / 5.65 | 3.78 / 4.23 | **5.05 / 5.65** | 1 | 0.76 / 0.62 |
| bytes allocated, 100k / 1M | 912 / 1070 | 805 / 959 | **912 / 1070** | 92 | 38 / 69 |
| sibling retains per op, 100k / 1M | 94.5 / 113.0 | 94 / 112 | **94 / 113** | 0 | 0 |
| server c=1 / c=8 | 739k (L60) / 757k (`REPORT.md`), other sessions | 667k / 671k (1M keys) | **593k / 602k** (1M -> 2M keys) | 865k / 1.09M | 918k / 1.02M |

(UPDATE/DEL "before" figures are quoted from `REPORT.md` and `DEL_REPORT.md` / L61 and are different sessions: only the
ratios and counts are comparable, not absolute ns. The in-place rows for this session are from section 3 and 6.)

* **Insert is exactly the same copy-and-release machine as the old persistent UPDATE, and nearly the same as the old
  DEL**: the per-insert allocation and retain counts equal the old persistent UPDATE's (5.05 / 5.65 allocator calls, 912 /
  1070 bytes, 94.5 / 113 retains: the path is rebuilt either way), the timing is within a few percent of both (413 / 690
  UPDATE, 393 / 675 DEL, 417-436 / 658-702 INSERT, different sessions), and the old UPDATE report's counts for "insert new" were an
  average over growth from empty (4.72 allocs), not a fixed-size cost. The in-place paths removed the machine for UPDATE
  and DEL; insert still has it. It is **5.2x an in-place UPDATE (100k)** and **4.3-4.8x an in-place DEL**.
  The difference to the old persistent UPDATE is in the frees: an UPDATE frees 5.05 / 5.65 objects (it replaces an entry
  and a path), an insert frees 3.81 / 4.25 (no old entry), so an insert leaves ~105 B of net heap growth behind.
* **Insert is not cheaper than DEL's persistent path**: it allocates one more object (the entry) and 0.2-0.4 more tables
  (splits) per op, while DEL allocates 0.25 fewer tables (collapses) and no entry.
* **COW/persistent comparison**: the fork's first insert (200 / 460 ns) is the cost of the *build* half only; the
  exclusive insert adds the release half. That is the same decomposition as for DEL (189 / 448 vs 393 / 675).

### Why insertion is structurally different

* **UPDATE keeps the shape.** The new entry replaces the old one in the same slot, so the table does not change size:
  one allocation, one pointer store.
* **DEL shrinks (or removes) a table.** An in-place DEL needs at most one allocation (the shrunk table) and moves survivors;
  no new subtree is ever created.
* **INSERT grows the structure.** 59-78% of inserts add a slot to the terminal table, and with the exact-size layout a
  table of n+1 slots cannot be built from the old n-slot allocation without a new allocation (no spare capacity).
  22-41% of inserts split an occupied slot and create a **new** pair table (possibly a chain). So an in-place insert can
  skip the ancestors, but it can never be allocation-free: **at least 2 allocations (entry + terminal table, or entry +
  pair table), 1 free** in the common case, against 5.66 / 4.26 today. Insertion also changes the live heap (net +~105 B
  per insert), so a growing tree gets slower with size (the 100k -> 1M growth in 3.1 and in the growing server runs).

---

## 8. Ownership-aware optimization candidates (analysis only, nothing implemented)

Common frame: today's in-place paths already define "exclusive": the branch's `Root` is the only holder of the root
table (`refs == 1`) and every table walked has `refs == 1`; shared prefixes fall back to the persistent path. An
insert mutates the *parent's slot* (a pointer store), so **the whole root-to-terminal path must be exclusive**, not
just the terminal table; a shared ancestor would show the new child to every other branch.

| # | Candidate | Preconditions / invariants | Work saved (measured/modelled) | Allocations | OOM safety | Branch/snapshot compatibility | Complexity / risk |
|---|---|---|---|---|---|---|---|
| **A** | **Rebuild only the terminal table, in place on an exclusive path** (free slot: allocate a table of n+1 slots, move the n old slots (no retain), insert the entry, store the new table in the parent's slot, free the old table; split: allocate pair table(s), reuse the existing entry's reference (no retain/release), store into the existing slot, no terminal rebuild at all) | `root.refs == 1` and every table on the path `refs == 1` (as `tryUpdateInPlace`/`tryDeleteInPlace`); key absent (so the walk ends at a free slot or a different-key entry); not a hash-exhausted bucket (fall back); `Root` passed as `*Root` to update `len` | skips ~3.7 of 4.65 table builds, all ~113 retains and ~117 releases, ~3.3 of 4.26 frees: **model 52 ns (100k), 100 ns (1M)** vs 417 / 658 (+15-30 ns real) | free slot: **2** (table + entry), 1 free; split: 2-3 (pair table(s) + entry), 0 frees | plan read-only first, allocate everything, then an infallible apply (the `tryDeleteInPlace` design): on failure nothing has been written, the new entry/table are freed | falls back wherever `refs > 1` on the path, exactly as UPDATE/DEL; a fork's path regains exclusivity after `deleteBranch` (measured: insert after dropping a fork costs the same as exclusive today, so no hidden state) | **moderate-low**: same plan/apply structure and the same test matrix as `tryDeleteInPlace` (38 tests: exclusive/shared/fork/regained, OOM at every allocation point, `checkRefcounts`, randomized multi-branch model, bucket levels); ~150 LoC + tests; the one subtle point is the split chain that reuses the existing entry's reference |
| B | Mutate an existing exclusive table with **spare capacity** | needs a capacity field or over-allocation: **changes the table layout** (excluded by the task), refcount/`bits` semantics, `slotCount` (derived from `popcount(bits)` today), checks, memory accounting | saves one alloc + one free + a copy for the 59-78% free-slot inserts: about 20 ns hot (alloc+free pair 19-20 ns measured, plus memcpy), i.e. 10-25% of A's remaining 100-150 ns | 1 (entry) | trivial for the table, but the entry still allocates | unchanged | **not justified now**: costs memory (up to 2x per table) and a layout change for ~20 ns that A mostly delivers without it; revisit only if A is not enough |
| C | Avoid retain/release only, keep the path copy ("move" model) | every table on the path exclusive and the copy has to be a plan-then-apply (a copy that moves siblings out of a table that is still reachable from the root would corrupt it if a later allocation fails) | **43-56% of insert measured** (389 -> 170, 620 -> 300 ns) | still 5.65 allocs / 4.26 frees | needs the plan/apply split, i.e. the same machinery as A | same as A | strictly dominated by A in saving and not simpler; useful only as a **partial result** (and as the explanation of where A's savings come from) |
| D | Avoid sibling copies on shared paths | n/a | not possible: persistence requires a new version of every table on the path | n/a | n/a | n/a | the representation (immutable shared tables) fundamentally prevents it; only a different representation (not proposed) could change it |
| E | Merge the failed `tryUpdateInPlace` probe with the insert walk (one hash, one walk) | a combined `trySetInPlace` returning update/insert/ineligible | the probe: **19 ns (4%) at 100k, 44 ns (6%) at 1M** | none | none | none | trivial, and **subsumed by A** (A's walk is the probe) |
| F | Transient / edit-token ownership (Clojure style), `refs` replaced by an owner id | node header change, ownership redesign | would also allow in-place on partially shared paths | n/a | n/a | n/a | **excluded** by the task (redesign of ownership/refcounting); not analysed further |

Does the representation prevent in-place insertion? **No on exclusive paths; yes on shared paths.** The exact-size
tables prevent a *table-local* in-place insert (they force the terminal table to be reallocated), but not an insert that
rebuilds only the terminal table and swaps one pointer in an exclusive parent; **a design change is not required** for A.
Hash-exhausted buckets (0% of inserts here) should simply fall back to the persistent path, as in the existing in-place paths.

Payoff, derived by arithmetic from measured pieces (not a measurement): at the index level A takes an insert from
417-436 / 658-702 ns to roughly 70-80 / 115-130 ns (model + 15-30 ns; the probe is gone). At the server, c=1: 1,686 ns per
insert minus ~540-580 ns saved is ~1,100-1,150 ns, i.e. about **870-900k ops/s: the in-place UPDATE level (865k)**, which
is also the ceiling (the insert still has to allocate more than an UPDATE). At c=8 the global mutex still serializes: shortening the critical section from ~660 ns to
~130 ns is expected to move c=8 from ~600k towards the UPDATE/DEL level (~1.0-1.1M); both are bounds, not predictions.

---

## 9. Recommended next step

Implement **A: an ownership-aware `Index.tryInsertInPlace`** (consuming, `*Root`, read-only plan, one infallible apply,
2-3 allocations, same fallbacks as `tryDeleteInPlace`) and call it from `Engine.set` **instead of** (not after)
`tryUpdateInPlace`'s failed probe, i.e. a single walk that either updates, inserts or declines. Do not add spare
capacity, change the layout, redesign ownership, or touch the mutex. The evidence: 50% of an insert is sibling
refcount traffic that cancels out, 41-49% is the release cascade, a lock-free allocator would save only 18-25%, and the
server gap to UPDATE at c=1 is entirely the index.

What this will not fix: c=8 scaling (the mutex, L59), shared-path inserts, and the memory-latency component of a
growing tree.

---

## 10. Benchmark quality and caveats

* **Runs**: index level 5 process runs per size (libc), 3 per allocator/size for the ablation, 5 + 3 for the move model, 3
  for the micro-costs; rep 0 discarded; median of run medians; spread = (max-min)/median over runs. Server: 10 reps for the
  two growing scenarios (two matrices of 5, pooled; the first matrix is `server-summary-matrix1.json`, the second
  `server-summary-matrix2.json`), 5 for the others; Redis and Ramus alternate order every rep.
* **Noise**: cells above 10% are marked `*` and not used for conclusions. Not reliable: 0/100/1,000-key timings (spreads
  12-93%), 1M UPDATE and GET (16%/59%), the 1M `SPLIT` rows (invalid anyway), the `fast`-allocator move model at 1M (19%),
  `grow-empty` at both client counts (17-51%), Redis outlier runs in `grow-1m` c=1 (435k) and `grow-empty` c=8. Absolute
  ns and ops/s drift by about 10% between sessions (e.g. the 100k exclusive insert was 387 ns in an early single run,
  417-436 in the 5-run set, and 389 in the move harness); ratios within one table are stable.
* **Short windows** (L51): `grow-100k` 0.4 s, `grow-1m` 1.7 s, `del-1m` 1 s; the 100k tree scenario is low variance but
  short.
* **Growing workload**: `rbench --workload set` inserts only new keys, so the tree grows during the window (documented in
  section 2); it is never compared with UPDATE as if it were the same workload.
* **Instrumented numbers vs timings**: counts come from the generated copy (checked against production allocation
  behaviour in every table); timings never use it. The `move` copy is experiment-only and valid only for exclusive paths.
* **Not measured**: hardware counters (unavailable) so the cache-miss share is an inference; a real in-place insert
  (the lower bound is a model); memory/RSS growth; behaviour under multi-key transactions or TTL (not implemented).
* **Environment**: see the header. The server binary is built from the working tree with the uncommitted in-place DEL; SET
  is unaffected.

---

## 11. Files and reproduction

All in `bench/profile/`; raw results in `bench/profile/results/set/investigation/` (`counts.txt`, `index-*`, `move-*`, `micro-*`,
`server-*.json`, `server-summary-*.json`, `server-run*.log`, `sample-*`, `summary-*.txt`).

| File | Purpose |
|---|---|
| `set_profile.zig` | harness: `counts`, `timing <n> [libc\|smp\|fast]`, `loop <n> <s>`, `micro`, `move <n> [alloc]` |
| `make_instrumented_set.py` | generates the counter copy (counts only); fails if an anchor stops matching |
| `make_experiment_move.py` | generates the move-model copy (experiment only) |
| `run_set_index.sh`, `run_set_move.sh` | the timing and move matrices |
| `summarize_set_index.py`, `summarize_set_server.py` | aggregation (median of medians, spreads, pooling) |
| `set_server.py`, `set_server_sample.py`, `classify_server_sample.py` | server-level matrix, live-server `sample`, per-thread classification |
| `sample_split.py`, `sample_lines.py`, `sample_alloc_free.py` | phase / line / malloc-side attribution of `sample` call graphs |

```
python3 bench/profile/make_instrumented_set.py && python3 bench/profile/make_experiment_move.py
zig build-exe -OReleaseFast -fno-strip --dep engine --dep inst --dep mv -Mroot=bench/profile/set_profile.zig \
    -Mengine=src/engine/engine.zig -Minst=bench/build/profile/trie_index_instrumented_set.zig \
    -Mmv=bench/build/profile/trie_index_move_model.zig --name set_profile -femit-bin=bench/build/profile/set_profile
bench/build/profile/set_profile counts          # exact counts
bench/profile/run_set_index.sh 5 3              # timing matrix + ablation + micro (about 5 minutes)
bench/profile/run_set_move.sh                   # move model
python3 bench/profile/summarize_set_index.py bench/profile/results/set/investigation libc
python3 bench/profile/set_server.py run 5       # server matrix (about 10 minutes, needs redis-server and bench/build/rbench)
python3 bench/profile/set_server_sample.py 8    # live-server sample, then classify_server_sample.py
```

What remains after this task: the harness, generators, scripts and results above (all new, all outside `src/`); the two
generated copies live in the git-ignored `bench/build/profile/` and are rebuilt by the scripts.
