# RamusDB UPDATE cost versus Redis: investigation report

> Tooling note: the scripts named in this report were consolidated afterwards (`server_bench.py`, `index_bench.sh`,
> `summarize_index.py`, `tools/`); the table "Old script names" in `bench/profile/README.md` maps old to new. The method
> described here is unchanged. Raw results moved to `bench/profile/results/<op>/<study>/`.

Status: investigation only. `src/`, `build.zig` and `docs/` are unchanged. Everything below was
measured with the tools in this directory; raw outputs are in `results/update/investigation/`.

Machine: Apple A18 Pro, 6 cores (2 performance + 4 efficiency), 8 GB, macOS, Zig 0.17.1,
ReleaseFast, Redis from Homebrew. One machine, one OS: see "Validity" at the end.

How to reproduce:

    bench/profile/run.sh build                  # generates the instrumented copy, builds the harness
    bench/profile/run.sh counts                 # exact per-operation counts
    bench/profile/run.sh timing 100000          # timings, lower bounds, allocator ablation
    bench/profile/run.sh timing 1000000
    bench/profile/run.sh mt 100000              # same UPDATE executed by T threads in turn
    python3 bench/profile/server_sample.py ramus-fast 8 16   # live server under rbench + `sample`

## 0. Summary

* The premise needs one correction. The benchmark shows UPDATE parity only at 1 client. There, both
  servers are about 60% CPU-busy (RamusDB 62%, Redis 60%) and the run is bound by syscalls and the
  round trip, so it says little about the index. At 8 clients, pipeline 16, RamusDB reached
  757,000 UPDATEs/s against Redis's 1,228,000 (earlier matrix: 597,000 against 1,146,000;
  run-to-run spread on this machine is large, L48).
* An existing-key UPDATE in the index costs **413 ns** (100,000 keys) and **690 ns**
  (1,000,000 keys). A GET costs 17 and 45 ns. Redis reports **0.14-0.15 us per SET** inside the
  command. So the index update is about 3 times (100k) to 5 times (1M) Redis's, and about 25 times
  RamusDB's own GET.
* The cost is not hashing (1.3 ns) and not the key or value copy. It is **path copying plus
  reference traffic on the siblings**: 4 tables are rebuilt (about 98 slots), every one of the
  ~94 sibling slots is retained (its refcount is incremented, a different cache line each), and
  about 99 release calls decrement them again when the old path is dropped. On top of that come
  5 allocator calls. With libc malloc (what the macOS server uses) the allocator is about 29% of
  the UPDATE.
* In the server, the SET work under the global lock runs about 2.4 times slower than in a single
  thread (estimated), and each connection thread spends about 62% of its time parked on the
  mutex's futex. So at 8 clients the index cost is amplified by the lock design.
* The most promising direction by far is a **shape-preserving, in-place replacement on a uniquely
  owned path**: the measured lower bound is 75 ns (100k) and 109 ns (1M), 4-5 times cheaper than
  today. It is safe under the current global mutex under stated conditions (section 6), with no
  new synchronization.

## 1. The existing UPDATE call path

Server: `Server.serveConnection` reads, then `Server.execute` takes `mutex` (an `Io.Mutex`) and
calls `Connection.process`, which parses the buffered RESP commands, executes each, and formats
replies, all while holding the lock (`server.zig:166-170`). Then, per `SET`:

1. `commands.cmdSet` (`commands.zig:99`) calls `Engine.set(branch, key, value)`.
2. `Engine.set` (`engine.zig:108-113`): `branches.getPtr(branch)` (one string-hash lookup), then
   `index.set(b.root, key, value)`, then `index.release(b.root)` (drops the old version), then
   `b.root = new_root`.
3. `TrieIndex.set` (`trie_index.zig:299`):
   1. `newEntry(key, value)` (368): **one** allocation of 12 + key + value bytes (92 B for rbench's
      small profile), copies the key and the value in. This happens even when the key exists.
   2. `hash_fn(seed, key)`: Wyhash, 64 bits.
   3. `insertAt(root, 0, h, entry, &added)` (416), recursive, 5 hash bits per level, up to level 13:
      at each table it computes `pos` by popcount; **allocates a new table of the same size first**
      (`allocNode`, for failure safety); recurses (or, at the leaf, compares keys with `mem.eql`
      and, if equal, stores the new entry in place of the old one); then `copyRetain`s all other
      slots from the old table into the new one, incrementing each slot's child refcount.
   4. Returns `Root{new_node, len}`; `added == false` keeps `len`.
4. `TrieIndex.release(old_root)` (253) → `releaseNode` (395): decrements the old root; it is
   unshared (refs 1 → 0), so it **frees the table after releasing every slot** (each child's
   refcount decremented). The child on the updated path also drops to 0 and the cascade repeats;
   siblings (refs 2 → 1) are only decremented. The superseded entry is freed at the end.

Everything is O(depth) but with a large constant: depth is ~4, fan-out is 32.

### The DEL path, separately

`TrieIndex.delete` (314) → `removeAt` (539). Different from SET:

* It descends **without allocating** and allocates only on the way back up (`replaceSlot` 592 or
  `withoutSlot` 576). A **miss** returns the same root with one extra reference: 0 allocations,
  1 retain, about 3.75 tables read. That is cheap (like a GET plus one increment).
* A **hit** allocates one table per level that survives, and a level that is left with a single
  entry collapses into its parent (canonical form), so it allocates a little less than an
  UPDATE: 3.78 tables versus 4.05 (100k keys). It allocates no entry, and frees 5.03 objects.
  Measured: DEL 407 ns / 717 ns versus UPDATE 413 ns / 690 ns, so DEL and UPDATE cost the same
  within noise.
* `Engine.del` derives "existed" from `new_root.len != b.root.len`, no extra lookup.

## 2. Primary performance costs

Evidence (all at 100,000 keys, 64-byte values, 16-byte keys, random existing keys, libc malloc,
median of 7 reps unless noted; 1,000,000 keys in parentheses).

| Item | Result |
|---|---|
| UPDATE, `Engine.set` | 413 ns (690) |
| UPDATE, `Index.set` + `release` | 422 ns (696): the engine adds nothing measurable (a 5-byte branch-name lookup) |
| GET, `Index.get` | 17 ns (45) |
| Hash of the key | 1.3 ns (1.7): negligible |
| UPDATE with `smp_allocator` | 304 ns (604) |
| UPDATE with an unlocked size-class freelist | 293 ns (582) |
| Lower bound A: lookup + one entry alloc/copy/free (what a path-in-place update would still pay) | 75 ns (109) |
| Lower bound B: lookup + overwrite the value bytes in place | 24 ns (54) |
| Insert a new key (single pass from empty, includes growth) | 370-560 ns (459-478): varied between two runs, treat as indicative |
| DEL of an existing key | 407 ns (717) |

Where the 413 ns go, three independent views that agree:

* **Allocator ablation**: 413 → 293 ns: **about 120 ns (29%)** is malloc/free (libc `xzone`
  malloc here; `smp_allocator` is already within 4% of an ideal unlocked freelist).
* **`sample` of the isolated update loop** (4,241 samples): malloc family including zeroing
  41.9%, `releaseNode` 32.7%, `insertAt` (with the inlined `copyRetain`) 24.4%, hashing and key
  compare about 1%.
* **`sample` of the live server**, c=1: index compute is split 40% malloc, 34% `releaseNode`,
  26% `insertAt`; at c=8 the same 43% / 28% / 30%.

So: ~30-40% allocator, ~30% releasing the old path (a decrement on every sibling plus freeing),
~25-30% building the new path (a copy and an increment on every sibling), ~1% hash and key
compare. After removing the allocator, what is left is ~290 ns for about 95 increments +
99 decrements, i.e. 1.5 ns per touched refcount at 100k keys (working set about 13 MB, mostly in
cache) and 3 ns at 1M keys (about 130 MB, partly in DRAM). That growth with data size shows the
siblings' refcount cache lines are the memory-bound part. GET touches the same 4 tables but writes
nothing and touches no sibling, which is why it is 25 times cheaper.

## 3. Allocation and node-copy counts (exact)

From the instrumented copy (`counts.txt`); the copy allocates exactly like production over
1,519,541 / 6,889,145 allocations (bytes, frees and live bytes equal), so the counts describe
production. Averages per operation:

| Per operation | UPDATE 100k | UPDATE 1M | insert new 100k | DEL hit 100k | GET hit 100k | DEL miss 100k |
|---|---|---|---|---|---|---|
| tables entered (path depth) | 4.05 | 4.65 | 3.40 | 4.03 | 4.05 | 3.75 |
| **tables copied (allocated)** | **4.05** | **4.65** | 3.72 | 3.78 | 0 | 0 |
| slots in the copied tables | 98.5 | 117.7 | 88.2 | 96.8 | 0 | 0 |
| **slots copied and retained** | **94.5** | **113.0** | 84.2 | 93.8 | 0 | 0 |
| refcount increments, tables / entries | 87.2 / 7.3 | 100.7 / 12.3 | 74.5 / 10.0 | 86.4 / 7.6 | 0 | 1 / 0 |
| release calls, tables / entries | 91.3 / 8.3 | 105.3 / 13.3 | 77.9 / 10.0 | 90.5 / 8.6 | 0 | 1 / 0 |
| entries allocated | 1 | 1 | 1 | 0 | 0 | 0 |
| **allocator alloc calls** | **5.05** | **5.65** | 4.72 | 3.78 | 0 | 0 |
| **allocator free calls** | **5.05** | **5.65** | 3.40 | 5.03 | 0 | 0 |
| requested bytes allocated (= freed for UPDATE) | 912 | 1,070 | 828 | 805 | 0 | 0 |
| hash calls | 1 | 1 | 1.3 | 1 | 1 | 1 |

* Depth histogram of UPDATE at 100k keys: 3 tables 4.7%, **4 tables 86.2%**, 5 tables 8.8%.
  At 1M: 4 tables 38%, 5 tables 59%.
* "Nodes copied per UPDATE" is therefore **4, not 1**, but the real work is the **94 slots
  retained**: the path is root (32 slots), level 1 (32), level 2 (32), level 3 (about 3).
  Each retained slot increments a refcount in the child's own header: roughly 88 distinct
  table headers plus 7 entries, all separate cache lines.
* Allocation sizes per UPDATE (requested): three tables of 264 B (8-byte header + 32 slots),
  one small table (~32 B), one 92 B entry. Under `smp_allocator` every request is rounded up to a
  power of two (264 → 512 B), so the three big tables occupy 512 B each: 1,522 B of size-class
  space per UPDATE for 912 B requested. libc malloc rounds much less.
* Values: **one** allocation and **one** copy of key+value into a fresh entry, **one** free of
  the old entry. Nothing else copies value bytes.
* Key data (investigation point 7): yes, the key is copied again (16 B) into the new entry
  although it already exists, because key and value share one allocation. The cost is the
  allocation (lower bound A, 75 ns, includes the whole alloc + copy + free), not the 16 bytes.
  Splitting the key out would save a 16-byte memcpy and cost a second pointer chase on every GET.
  Not worth it.
* Refcounts are plain non-atomic `u32` increments/decrements (no atomics, no fences): cheap per
  op, expensive in count and in cache lines touched.
* A write of an identical value still does the full path copy; there is no "value equal"
  short-circuit.

## 4. Comparison with Redis's mutable update

| | RamusDB (persistent HAMT) | Redis (mutable hash table) |
|---|---|---|
| Lookup | hash + 4 table reads | hash + bucket chain (with prefetching) |
| Structural change for an existing key | **copy 4 tables, retain ~94 slots, free 4 tables, release ~99 slots** | **none**: the entry's value pointer is replaced |
| Allocations | 5 (4 tables + entry) | about 1 (the new value) |
| Frees | 5 | about 1 (the old value) |
| Cache lines written | ~100 (every sibling's refcount, 4 new tables) | ~3 |
| Cost measured | 413 ns / 690 ns in the index | **140-150 ns per SET** (`INFO commandstats`: `usec_per_call` 0.14 and 0.15 over 13-22 million calls; includes lookup, value replace, free) |
| What the extra cost buys | O(1) branches/snapshots, structural sharing, failure-atomic writes | nothing (no versions) |

Redis cost is O(1) in cache lines per write; RamusDB's is O(depth × fan-out). RamusDB's GET is
cheap precisely because the persistent structure makes reads allocation-free and write-free.

Whole-server view: at c=1, P=16 RamusDB spends 0.84 us of server CPU per op, about half of it
in the index (0.41 us, matching the isolated harness); Redis spends 0.85 us per op of which the
command itself is 0.14. The rest, in both, is syscalls (`recvmsg`/`sendmsg`/`read`/`write`) and
parsing. That is why the c=1 comparison looks like parity: the client and the syscalls dominate,
and RamusDB's lighter I/O path (no I/O threads, no event loop wakeups) offsets its heavier index.
When the server is the bottleneck (c=8) the index cost shows.

At c=8 (RamusDB, 8 server threads, one global mutex):

* 757,000 ops/s, server CPU 114%, p99 729 us (Redis: 1,228,000 ops/s, 92% process CPU, p99 211 us).
* Per-thread samples: 62% in `futexWait` (`Io.Mutex`: no spinning; a contended lock goes
  straight to a futex wait, `unlock` wakes one waiter), 25% waiting in `recvmsg`, 13% running.
  Eight threads at 13% is one core: the lock is the serial section.
* Estimated SET cost under the lock: 114% CPU / 757,000 = 1.5 us CPU per op, 64% of the compute
  samples in the index → about 0.97 us per SET, versus 0.41 us at c=1 and in the isolated
  harness. Approximate (it combines sampled shares with `ps` CPU time).
* A user-space control (FIFO ticket lock, no futex, 100,000 keys, same UPDATE executed by T
  threads in turn): per-UPDATE cost 410 ns at 1 thread, 479 ns at 2 threads (batch 16),
  433 → 696 ns at batch 1. So handing the structure between cores alone costs +17% to +60%
  (the new root and tables and the siblings' refcount lines migrate between cores, and frees
  cross threads). The 4- and 8-thread rows (1,040 and 61,613 ns) are **not valid**: this machine
  has 2 performance cores, so spinning threads preempt the lock holder (L48).

The multiplier at c=8 therefore comes from three things in order of confidence: the per-UPDATE
cost itself (measured), cross-core migration (measured partially), and futex lock handoff
(visible in samples, not isolated).

## 5. Potential optimizations, ranked by expected impact and complexity

Numbers marked "measured" are bounds measured in this harness; all others are estimates.

| # | Idea | Expected effect on UPDATE | Complexity / risk |
|---|---|---|---|
| 1 | **Shape-preserving in-place replacement on a uniquely owned path**: walk down checking `refs == 1` on every table; if the whole path to the leaf is unique, swap the leaf slot to the new entry (after allocating it) and free the old entry; otherwise fall back to today's copy. No table is copied, no sibling touched. | 413 → ~75 ns (100k), 690 → ~109 ns (1M): **−80 to −85%** (lower bound A, measured). Likely the biggest single win in the server too, since the index is ~64% of server compute at c=8. | Medium. Touches only `set`'s existing-key case; semantics depend on the ownership invariants in section 6. Insert and delete (shape-changing) are not covered. |
| 2 | Choose the allocator in the server instead of inheriting libc malloc (pass `std.heap.smp_allocator` or a size-class pool from `server_main.zig`) | 413 → 304 ns (−26%) at 100k, 690 → 604 (−12%) at 1M. Linux ReleaseFast already gets it by default. | Low; no engine change. Needs a server-level measurement; multi-thread behaviour (cross-thread frees) and memory use must be checked (L56/L57). |
| 3 | Move parsing and reply formatting out of the global lock; lock only around `engine.set/get/del`; spin-then-park instead of an immediate futex wait; or a lock per batch of already-parsed commands | Not isolated; removes the ~0.1 us of parsing per command from the serial section and shortens each handoff; matters at c≥2. | Low-medium; touches `Connection.process`/`server.zig` (L40). Gains are bounded by the index cost, so do it after #1 or together with a re-profile. |
| 4 | Overwrite the value bytes of a unique entry in place when the length is unchanged (needs #1's uniqueness check on the entry too) | 75 → ~24 ns (100k) (lower bound B, measured): another −50 ns on top of #1. | Low once #1 exists; but readers holding a slice from before the write would see bytes change instead of a freed buffer (L17 already forbids that). Adds an equality short-circuit for free. |
| 5 | Transient/edit-token ownership (Clojure style): nodes created by the current writer carry an owner id and may be mutated without refcounting siblings; applies to insert and delete too | Would also cut insert/delete (562 / 407 ns) | High: changes node layout and the ownership model; needs a design. Do not start before #1's results. |
| 6 | Apply a pipeline batch with one path copy (group commit): intermediate roots of a batch are discarded anyway | With #1 this is already covered for UPDATE. | Medium; mostly redundant with #1. |
| 7 | Reduce refcount traffic by wider or narrower tables, or by exactly-sized-table tuning | Unknown; depth and fan-out trade copy size against depth. | Medium; touches the on-memory format. Only if #1 is rejected. |
| 8 | Skip the write when the new value equals the stored one | Only for workloads that rewrite identical values (not measured) | Trivial; costs one compare on every UPDATE that does change the value. |

## 6. Risks to branch isolation and memory safety; when in-place mutation is safe

Facts from the code:

* `Node.refs` and `Entry.refs` are non-atomic `u32`. A child's `refs` counts **parents' slots
  pointing to it**, not versions. `Root` is a plain `{node, len}` value; the engine holds one
  counted reference per branch (`createBranch` retains the source root, O(1)).
* The server serializes everything under one mutex (L40); the engine is single-threaded (L18).
* `Engine.get` returns a slice into the entry, valid until the next write to the branch (L17).
  The server copies it into the reply buffer under the lock.
* `Engine.set` is failure-atomic: all allocation precedes the first mutation. A failed allocation
  leaves the branch unchanged.

**When in-place replacement of the existing key's slot is safe**, all of these must hold:

1. **The whole path is uniquely owned, checked top-down.** Every table from the root to the leaf
   must have `refs == 1`. A child with `refs == 1` below a **shared** parent is still shared
   between two versions (the count is per parent slot), so checking only the leaf table is wrong.
   The first table with `refs > 1` (or the first root with more than one counted holder) switches
   to the existing copy path from there down; its copies are then unique.
2. **Every holder of a version holds a counted reference.** Branches, forks, and any temporary
   "snapshot" must `retain`. Then `refs == 1` on the root truly means "only this branch can see
   this table". Any code path that keeps a `Root` value without retaining it (for example a
   future cache of `Root`s or an iterator) would see mutated data.
3. **The leaf slot is replaced, the old entry's bytes are not overwritten.** An entry can be
   shared by several versions (`refs > 1`) even when the table holding it is unique (an
   older version that was path-copied still points at it). Swapping in a newly allocated entry
   and releasing the old one is correct either way (the release only frees it when no version
   holds it); overwriting the bytes of the existing entry (idea #4) additionally requires
   `entry.refs == 1`.
4. **Shape is unchanged**: replacing an existing key in a table or bucket changes no bitmap,
   no slot count, no `len`. This is why only the existing-key SET qualifies. Insert and delete
   change table sizes (tables are allocated with exactly `n` slots), and delete may collapse
   levels; they would need `realloc` or a different design.
5. **Exclusion from any reader that does not hold a reference.** Under the global mutex there is
   none. This is the only guarantee in the current server: the uniqueness test and the swap must
   run inside the same critical section as the readers, and no other thread may `retain` (fork a
   branch) between the test and the swap.
6. **Order of operations preserves failure atomicity**: allocate and fill the new entry first (the
   only fallible step), then do the infallible pointer swap, then release the old entry.

**What would be needed for more concurrency**, none of which exists today:

* A read-write lock (reads in parallel, writes exclusive) keeps everything above valid: a writer
  excludes all readers, so a reader never sees a half-changed table. `Engine.get` must stay
  strictly read-only, and slices returned to readers must not outlive the read lock.
* Lock-free readers (RCU/epoch style) additionally need: a release-store of the 8-byte slot (a
  shape-preserving replace is a single aligned word write, so a reader sees the old or the new
  entry, never a torn one); **deferred reclamation of the old entry** until no reader can hold
  it (epochs or hazard pointers), instead of the immediate free; and atomic refcounts if more
  than one writer thread could touch shared subtrees. The branch isolation property then
  depends on the memory model, not on one lock.
* Writers on different branches in parallel are **not** safe even with per-branch locks: branches
  share subtrees, so their `retain`/`release` on shared nodes race. They would need atomic
  refcounts (extra cost on every copy: the one thing in-place avoids).

**Risks to watch for in an implementation:**

* Isolation bugs from condition 1: checking only the leaf, or checking the root's counted holders
  but not the intermediate tables. Fork then write on both sides is the classic test.
* Use-after-free: freeing the old entry while a slice from an earlier `get` in the same critical
  section is still used (L17 already forbids it; in-place makes the stale slice read freed
  memory immediately).
* `checkRefcounts`/`census` must hold after every step (they are the existing oracle); memory
  reports that rely on structural sharing counts (`sharedRows`) will change.
* Hash-collision buckets (level 13) replace entries in a table of equal-hash keys: same rule.
* Debug/safe builds: the Zig safety allocator would catch a free of a still-referenced table, but
  the in-place path needs its own test with forks, deletes of a branch holding the shared path,
  and an allocation failure injected between the new-entry allocation and the swap.

## 7. Recommended next experiment

Smallest experiment that gives decisive evidence while keeping `src/` untouched:

1. **Scratch copy.** Copy `src/` to `bench/build/exp/src/` and patch only `TrieIndex.set` there:
   a fast path that walks the path with `refs == 1` checks and falls back to `insertAt` on the
   first shared table. Build the harness against it (point `-Mengine=` in `run.sh` at the copy;
   the harness itself needs no change) and compare, on the same machine, with the production numbers
   in this report: success is isolated UPDATE ≤ 150 ns at 100,000 keys and ≤ 200 ns at
   1,000,000 (lower bounds were 75 and 109).
2. **Correctness oracle before any server number**, using the copy's own tests plus a randomized
   model check: a few million random `set`/`del`/`createBranch`/`deleteBranch` operations over
   several branches against a hash-map-per-branch model, `checkRefcounts` after every operation
   and a full compare on every branch periodically, including fork-then-write-both-sides, forks
   taken immediately before and after an update, and an injected `OutOfMemory` between the entry
   allocation and the swap.
3. **Server-level confirmation.** Build `ramusdb-server` from the scratch copy and rerun
   `server_sample.py` for c=1 and c=8, P=16 and the usual UPDATE cell of the matrix. Success is
   at least +30% at c=8 and no change at c=1 (where the server is not the bottleneck, L60).
4. **Two cheap controls in the same session**, so the effects are not confused: (a) the
   stock server with `smp_allocator` from `server_main.zig` (expected −26% index time), and
   (b) parsing moved outside the lock (idea #3), since at c=8 those compete with the index
   change for the same gain.

Decision rule: if #1 and #2 pass, the in-place path is worth proposing as a production change
with its ownership invariants written into `index.zig` and an entry in `LIMITATIONS.md`; if the
server shows less than +15% at c=8, the lock (L59) is the real limit and idea #3 comes first.

## Validity and caveats

* Instrumented counters are never used for timing; timings use the unmodified Engine/TrieIndex.
  The instrumented copy is verified to allocate identically to production.
* Timings are single-thread, in-process, random existing keys, uniform; the first rep is a
  warm-up and the median of 7 is reported (spread under 5%; two separate runs of the 100k timing
  gave 403 and 413 ns for `Engine.set` UPDATE). The harness's dataset has no branches and no hash collisions, so
  every path is unique: the best case for idea #1. With many live forks, a fraction of paths are
  shared and use the copy path.
* The `sample` shares are statistical (1 ms interval); attribution of inlined code
  (`copyRetain` into `insertAt`) is by symbol. The c=8 "0.97 us" estimate and the "2.4 times"
  slowdown are approximate; the 4- and 8-thread ticket-lock rows are invalid (L48).
* macOS libc malloc is not representative of Linux defaults (L57). All absolute numbers here are
  for this machine; ratios between variants are the portable part. Real conclusions about the
  c=8 comparison need a machine with enough cores to separate client and server (L48).
* Redis figures come from `INFO commandstats` of the runs sampled here (`usec_per_call` is the
  command's own time, excluding I/O and parsing); RamusDB figures are the engine call alone,
  so the two are comparable as "command time", not as end-to-end latency.
