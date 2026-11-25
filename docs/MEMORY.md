# RamusDB memory management

Status: the index is a **Zig-native, persistent, reference-counted HAMT**
(`src/engine/trie_index.zig`) on the caller's allocator. Memory of a version is freed
the moment its last owner releases it. This replaced the libhamt-plus-arena prototype
(Phase 5b, option F of the earlier review). The history is kept at the end.

Numbers come from `zig build memreport` and `zig build bench -Doptimize=ReleaseFast`
(Zig 0.17.1, 64-bit macOS, one machine; timings vary by roughly 10-30% between runs).
Sizes are *requested* bytes unless stated.

## 1. How memory is owned

| Thing | Allocated by | Owned by | Freed |
|---|---|---|---|
| `TrieIndex` struct | `Index.create` (gpa) | `Engine` | `Engine.deinit` (asserts nothing else is left) |
| Table (header + slots) | `set` / `delete`, one per level of the written path | the slots of other tables and the roots that point at it, counted in `refs` | when `refs` reaches 0, recursively releasing its slots |
| Entry (key and value in one allocation) | `set` | the table slots pointing at it, counted in `refs` | when `refs` reaches 0 |
| `Root` (`{node, len}`) | by value, no allocation | one owner (a branch), holds one reference to `node` | `Index.release` |
| Branch names, branch table | `Engine` (gpa) | `Engine` | `deleteBranch` / `deinit` |
| Slices returned by `get` | n/a (point into an entry) | borrowed | valid while the branch's root is held |

Rules (see `index.zig`): `emptyRoot`, `set` and `delete` return an owned root; input roots
are borrowed; a new owner `retain`s; every owner `release`s exactly once. The engine gives
each branch exactly one reference and replaces it on every write.

Invariants and how they are checked:

1. *`refs` of every table and entry equals the number of references found* (owner roots
   plus slots pointing at it). `Index.checkRefcounts` recomputes this by walking all roots;
   `Engine.checkIndex` calls it for the branches. Used after the model-based tests, after
   every branch deletion, and in the sharing tests.
2. *Nothing is leaked and nothing reachable is freed:* `Stats.liveBytes()` (allocated minus
   freed, a counter) must equal the bytes reachable from the roots (a walk). The same
   check; a mismatch is `error.LiveBytesMismatch`.
3. *`Index.deinit` asserts that no root and no byte is left*, and the tests run on
   `std.testing.allocator`, which reports leaks and double frees.
4. *Failure safety:* on `error.OutOfMemory` the input version is unchanged and nothing
   leaks. Tested by failing every single allocation of a scenario
   (`std.testing.checkAllAllocationFailures`, four hash functions that reach different
   paths) and by failing every allocation of a write on a populated index.
5. *Canonical shape:* the structure depends on the key set, not on the history. A key
   set reached by inserts and deletes has exactly the same tables as one built directly
   (tested for the real hash and for three weak hashes).

The tests are able to fail: seven deliberate bugs (a missing retain, a leaked release, no
collapse on delete, a wrong `len` on overwrite, a reference taken before the last
fallible step, a wrong survivor in a bucket, a lookup that ignores collisions) were
each caught.

## 2. Structure, in short

* 64-bit Wyhash of the key (`Options.seed`, `Options.hash_fn`), 5 bits per level, tables
  with up to 32 slots stored compactly behind a bitmap; slots are tagged pointers to an
  entry or to a child table.
* An entry sits as high as it can and descends only when another key needs its slot.
  After 13 levels the hash is exhausted: entries with identical 64-bit hashes share a
  *bucket* (a node scanned linearly). Collisions cost time, never correctness.
* `set` / `delete` copy the tables on the path and share the rest: each copied slot takes
  a reference. Deleting collapses tables back to canonical shape.
* An entry stores its key and value together: `{refs, key_len, value_len}` = 12 bytes
  plus the bytes.

Full details are in the header comment of `trie_index.zig`.

## 3. Measurements

### 3.1 Cost of a dataset (16-byte values, keys `key:N`)

| N | live | live per key | payload per key | overhead | live allocations |
|---:|---:|---:|---:|---:|---:|
| 1,000 | 46.7 KiB | 47.8 B | 22.9 B | 2.09x | 1,307 |
| 10,000 | 465.1 KiB | 47.6 B | 23.9 B | 1.99x | 12,335 |
| 100,000 | 4,888 KiB | 50.1 B | 24.9 B | 2.01x | 132,274 |

The live counter and the reachable bytes agree in every row.

### 3.2 Overwrites: no growth (N = 10,000)

Live memory stays at 465.1 KiB across five rounds of overwriting every key, while
cumulative allocation grows by about 6.2 MiB per round (about 630 B and about 4
allocations per write); all of it is freed again.

### 3.3 Sharing between branches (N = 10,000, 100 writes per branch)

| Branches B | rows shared | rows if unshared | live | B+1 full copies | saved |
|---:|---:|---:|---:|---:|---:|
| 1 | 10,495 | 24,668 | 484 KiB | 930 KiB | 48.0% |
| 10 | 104,155 | 135,674 | 662 KiB | 5,116 KiB | 87.1% |
| 100 | 1,039,146 | 1,245,734 | 2,453 KiB | 46,973 KiB | 94.8% |

Branch creation allocates nothing (tested).

### 3.4 Deleting branches

10 branches with 1,000 writes each, then all deleted: live 1,451 KiB back to 465 KiB,
which is exactly main's size before they existed (the branches returned 100% of what
they added).

### 3.5 Time and real memory, against the arena version (`zig build bench -Doptimize=ReleaseFast`)

100,000 keys, 16-byte values. "Before" is the libhamt+arena version, one run
(`legacy/libhamt-adapter/bench_baseline.txt`); "after" is the range of three runs.

| Step | Before | After |
|---|---:|---:|
| Insert new keys | 452 ns | 309-333 ns (first run 558 ns, cold) |
| Get | 98 ns | 24-36 ns |
| Overwrite all keys (x3) | 466 ns | 318-348 ns |
| Write on a freshly forked branch | 446 ns | 290-304 ns |
| Delete a branch that owns 0.9 MiB | 375 ns (freed nothing) | about 378,000 ns (frees it) |
| Memory after building the dataset | 189 MiB | 4.8 MiB |
| Memory growth from 300,000 overwrites | +771 MiB | 0.0 MiB |

Reading these honestly: the new version is not slower on writes or reads here, and
reclaiming has a visible cost only where memory really is returned: deleting a branch is
a synchronous free of everything it owns (L35). I did not run the old version more than
once, so differences of tens of percent in the first three rows should not be
over-interpreted; the memory rows are orders of magnitude.

## 4. Known costs and limits (see `LIMITATIONS.md`)

* A write copies the path even when the branch is the only owner of it (L34); updating
  uniquely-owned tables in place needs a consuming `set` and is not done.
* Releasing a large exclusively-owned version is one long call (L35).
* Reference counts and lengths are `u32` (L32). The default seed is fixed (L33).
* Single-threaded: counts are plain integers (L18).
* A `get` slice is valid only while the branch's root is held (L17).

## 5. History: the earlier prototype and the decision

The first prototype wrapped the C library libhamt and put every allocation in one arena
(`free` was a no-op) because libhamt has no reference counting and `hamt_delete` on one
version frees tables shared with others. The Phase 5 review measured the consequences:
about 1.3 KB of garbage per write (16x the live size of a key), 94-99% of allocated memory
was garbage, 400,000 writes on 100,000 keys held 960 MiB, and deleting branches was not
even the main source of garbage (superseded paths on writes were). Options considered:
keep the arena; Boehm GC; mark-and-sweep over tracked allocations; a copying collector
into a fresh arena; a refcount patch for libhamt (E); and a Zig-native refcounted HAMT
(F). Option F was chosen over E because the patch touches more than ten places in
foreign C code without Zig's safety, fixes none of libhamt's other bugs (L7, L8) and keeps
its constraints (tagged values, key by pointer, panic on out-of-memory), while a native
trie is about 500 lines, closes all of those, and makes enumeration and diff feasible (L22).
The old adapter, census and benchmark baseline are archived in `legacy/libhamt-adapter/`.
