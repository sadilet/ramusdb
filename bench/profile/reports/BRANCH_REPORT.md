# Phase 6.2: branch economics

What does BRANCH cost, what do writes cost after a fork, how fast does a branch get back to in-place
mutation, how much memory does divergence take, how do uniform and Zipfian writes differ, what do many
branches cost, and what happens when branches are discarded. Measurement only: nothing in `src/`,
`build.zig` or the server was changed.

Setup: Apple A18 Pro (2 performance + 4 efficiency cores), 8 GB, macOS 26.6, on AC power, Zig 0.17.1
`ReleaseFast`, libc `malloc` (what `init.gpa` is on macOS, see L57), engine level (no network), 16-byte
keys and 64-byte values (the `rbench` "small" profile), 1,000,000 keys unless stated. One thread.
Raw records and the complete tables: [`../results/branch/run1/`](../results/branch/run1/) (`summary.md`);
[`run2/`](../results/branch/run2/) is a second full run, see "How far to trust the numbers".

## Answers

| # | Question | Answer |
|---|---|---|
| 1 | Cost of BRANCH | **About 55-70 ns and one 16-byte allocation (the name), independent of index size**: 63 / 54 / 55 / 61 / 70 ns at 1k / 10k / 100k / 1M / 5M keys (5,000x more keys, 1.1x the time; run 2: 0.97x). The index allocates nothing and its live bytes do not change; the only effect on the tree is one reference count on the root table. Cheaper than one in-place write (150 ns). |
| 2 | Write penalty right after a fork | **3.2-3.6x slower** for the first ~30,000 uniform writes (about 500 ns against 150 ns; 2.0M against 6.6M writes/s), **11.6x the bytes** (1,069 B against 92 B per write) and 5.7 allocations against 1. It is paid by **whichever branch writes, including the parent**: writing on `main` while the fork lives gives the same times (within 3% after the first window, where it is 9-12% slower in the noisiest slice) and exactly the same in-place shares. |
| 3 | How quickly paths become exclusive again | **Slowly for uniform writes.** Share of writes done in place: under 1% through the first 1,000 writes, 8% at 3k-10k, 20% at 10k-30k, 41% at 30k-100k, 62% at 100k-300k, **85% only in the window 300k-1M** (by then 632k distinct keys, 63% of the data, were touched). The time penalty tracks it: 3.5x at the start, 2.0x at 100k-300k, 1.4x at 300k-1M. **Zipf 0.99 recovers in about 25-30x fewer writes** (50% in place at ~5k writes against ~150k): 14% in place in the first 100 writes, 51% by 3k-10k, 91% at 300k-1M. A COW write costs about 500-630 ns whatever the stage. **Deleting the other branch restores 100% in-place at once** (the `drop` arm: back to 1.0x of the unforked baseline in the next window). |
| 4 | Memory of branching and divergence | **Branching itself: 0 bytes in the index** (+16-83 B of malloc per fork for the name and the branch table). **Divergence: 67 MiB after 1M uniform writes** on a 100 MiB index (+67%), 111 B per distinct key touched at that point; 28 MiB after 1M Zipf writes. The cost per distinct key falls with the number of keys touched, because the writes of one branch share the path copies they make: 612 B at 100 keys, 455 B at 1k, 282 B at 10k, 165 B at 100k, 111 B at 1M. Writes are not diverged keys: 1M uniform writes touched 631,662 distinct keys, 1M Zipf writes 223,607. |
| 5 | Uniform against Zipf | Same cost per COW write; different *share* of COW writes. Zipf concentrates writes on few paths, so those paths become exclusive after a few thousand writes and later writes are mostly in place (91% against 85% at the end), and memory grows 2.4x less (28 against 67 MiB). Its first window is already 14% in place because the hottest keys are hit repeatedly. |
| 6 | Branch count and divergence | **Per-branch memory does not depend on the number of branches**: 2.69 MiB per branch for 10,000 distinct keys with 1, 10 or 100 branches alive (282 B per key), and 442 KiB for 1,000 keys. Branches do not share what they diverge: 100 branches x 10,000 keys add 269 MiB (2.7x the base) but still only **3.7% of 101 full copies** (1.4% at 1,000 keys per branch). The fixed cost of a fork stays ~130 B of malloc. |
| 7 | Discarding | Cost is proportional to what the deleted branch *exclusively* holds: an undiverged fork 15 ns; 10k diverged keys 2.3 ms (26k blocks); 95k keys 13 ms; 632k keys, 67 MiB, 45.7 ms (911k blocks, 50 ns each). Memory returns **exactly** (live bytes equal the base size, checked for every case). Deleting the *parent* while K branches live frees almost nothing (264 B - 272 KiB of 100-370 MiB) and is cheap; the **last** holder of the 1M-key tree frees 100 MiB (1,308,193 blocks) in about 46-50 ms (the L35 pause). |

## 1. Fork cost

Timed with a plain allocator, 1,000 forks in one block (the branch table grows during it); the allocation
columns come from a second pass with a counting allocator. Median of 5 runs.

| keys | fork ns | spread | single fork p50 / p99 ns | DELBRANCH ns (undiverged) | allocs / fork | malloc B / fork | index allocs | index live bytes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1k | 63 | 26% | 42 / 125 | 15 | 1.01 | 130 | 0 | +0 |
| 10k | 54 | 19% | 42 / 125 | 15 | 1.01 | 130 | 0 | +0 |
| 100k | 55 | 13% | 42 / 125 | 15 | 1.01 | 130 | 0 | +0 |
| 1M | 61 | 14% | 42 / 125 | 15 | 1.01 | 130 | 0 | +0 |
| 5M | 70 | 42% | 42 / 125 | 16 | 1.01 | 130 | 0 | +0 |

The single-fork columns are quantized by the 24 MHz clock (one tick is about 41 ns), so p50 = 42 is "one
tick"; the batch column is the usable figure. Root references after the forks equal the number of forks plus
one, as they should (1001). The 5M row is 16% above 1M with a 42% spread; run 2 gave 61.5 ns there, so the
increase is not established. What is measured is that the work does not scale with the keys: one name
allocation, one hash-table insert, one reference-count increment.

This is the engine, not the server. A `BRANCH` command over RESP adds parsing, the command mutex and a
socket round trip, which this harness does not include (L78).

## 2. Writes after a fork

Each arm starts from a fresh 1M-key engine, applies the same 50,000 warm-up updates, and then the same
write stream; windows are consecutive slices of that stream. Median of 5 runs, arm order rotated every run.
`base` is the unforked engine under the same stream (always 100% in place, 1 allocation and 92 bytes per
update, 150-160 ns).

| writes | uniform: distinct keys | fork ns (x base) | in place | Zipf 0.99: distinct keys | fork ns (x base) | in place |
|---|---:|---:|---:|---:|---:|---:|
| 0-100 | 100 | 555 (3.19x) | 0.0% | 86 | 481 (3.14x) | 14.0% |
| 100-300 | 300 | 493 (3.52x) | 0.5% | 232 | 386 (3.44x) | 27.0% |
| 300-1k | 1,000 | 507 (3.45x) | 0.9% | 689 | 370 (3.36x) | 35.0% |
| 1k-3k | 2,995 | 516 (3.45x) | 2.3% | 1,855 | 345 (3.10x) | 42.5% |
| 3k-10k | 9,951 | 506 (3.37x) | 7.9% | 5,421 | 310 (2.83x) | 51.3% |
| 10k-30k | 29,544 | 484 (3.22x) | 20.1% | 14,007 | 287 (2.66x) | 61.6% |
| 30k-100k | 95,133 | 409 (2.68x) | 41.0% | 38,451 | 252 (2.36x) | 73.0% |
| 100k-300k | 258,876 | 317 (2.05x) | 61.6% | 92,359 | 200 (1.88x) | 83.3% |
| 300k-1M | 631,662 | 226 (1.40x) | 85.2% | 223,607 | 155 (1.45x) | 90.9% |

(Distinct keys are cumulative up to the end of the window. After the first window the Zipf baseline is 106-112 ns: the hot
keys are cache-resident.) Allocation behaviour of the forked branch, uniform: 5.66 allocations and 1,069
bytes per write in the first window, 2.94 and 472 at 100k-300k, 1.75 and 238 at 300k-1M. A COW write
(5.7 allocations, ~1 KB, 4-5 tables copied with ~100 reference-count increments) costs 500-630 ns; the
window's time follows its COW share. Why recovery is slow follows from the ownership rule (L58, L62, L66):
a write is in place only if **every** table on the path has one reference. After a fork, the first write
copies the root table; each of its 32 children is then shared by two root tables, so every subtree is
privatized separately, one first-touch at a time. A 1M-key tree has ~308,000 tables, mostly at the bottom,
and a uniform stream needs hundreds of thousands of writes to touch most of them. Zipf reaches the hot
paths almost immediately.

Two checks that the picture is not an artifact:

* **Symmetry.** Writing on `main` while `dev` is alive (arm `forkmain`) gives the same times and the same
  in-place shares as writing on `dev`, within 1-3% except in the cold first window.
* **Recovery by dropping the other branch.** In the `drop` arm `main` is deleted after 10,000 writes
  (1.8 ms for uniform, which frees 2.68 MiB in 26,013 blocks; 0.9 ms and 1.63 MiB for Zipf). From the next window
  on, 100% of the writes are in place and the time is the baseline's (1.07x, 1.03x, 1.02x, 1.01x), although
  the branch still holds the structure it had copied or shared before.

Inserts of new keys instead of updates behave the same way (uniform insert, same layout of tables in
`summary.md` section 4): 3.6x in the first window, 3.3x at 1k-3k, 2.3x at 30k-100k, 1.5x at 300k-1M; 86%
in place in the last window.

## 3. Memory of a diverging fork

`Δ live` is the index's exact live bytes (`Stats.liveBytes`) minus the value right after the fork; it equals
the bytes reachable from the roots (census) at every row, and `Engine.checkIndex` passes after every run.
The unforked baseline adds nothing for updates (an update replaces an entry of the same size). The malloc
figure (`malloc_size` summed over live blocks) is 6-7% higher than the requested bytes.

| writes | distinct keys | Δ live (uniform) | B per distinct key | distinct keys | Δ live (Zipf) | B per distinct key |
|---:|---:|---:|---:|---:|---:|---:|
| 100 | 100 | 59.8 KiB | 612 | 86 | 52.4 KiB | 624 |
| 1,000 | 1,000 | 444.6 KiB | 455 | 689 | 321.2 KiB | 477 |
| 10,000 | 9,951 | 2.68 MiB | 282 | 5,421 | 1.63 MiB | 316 |
| 100,000 | 95,133 | 15.01 MiB | 165 | 38,451 | 7.88 MiB | 215 |
| 1,000,000 | 631,662 | 67.04 MiB | 111 | 223,607 | 28.19 MiB | 132 |

After 1M uniform writes the two branches hold 167 MiB between them, 83.5% of two full copies. Only 9.8% of
the tables are still shared by both, but the 33 MiB that are shared are mostly entries: the 368k keys never
overwritten. `dev only` and `main only` are equal for updates: each overwritten key leaves one old entry
reachable from `main` alone and one new entry from `dev` alone, and each path copy likewise. For inserts,
`dev only` grows with the new keys and `main only` is just the replaced tables.

## 4. Many branches

`main` holds 1M keys. K branches are forked from it and each one writes its own set of w **distinct** keys
(disjoint sets cut from one random permutation, each key written once).

| K | w per branch | Δ per branch | B per diverged key | total added | added / base | live / (K+1) full copies |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 58.1 KiB | 595 | 58.1 KiB | 0.1% | 50.0% |
| 1 | 10,000 | 2.68 MiB | 281 | 2.68 MiB | 2.7% | 51.3% |
| 10 | 10,000 | 2.69 MiB | 282 | 26.9 MiB | 26.9% | 11.5% |
| 100 | 100 | 59.9 KiB | 614 | 5.85 MiB | 5.8% | 1.05% |
| 100 | 1,000 | 442.3 KiB | 453 | 43.2 MiB | 43.2% | 1.42% |
| 100 | 10,000 | 2.69 MiB | 283 | 269.4 MiB | 269.2% | 3.66% |

Incremental memory per branch is the same for the first and the hundredth branch (min-max 2.68-2.71 MiB at
w = 10,000, K = 100), and the K forks themselves add 0 bytes of index and 16 / 61 / 83 B of malloc **per
fork** at K = 1 / 10 / 100 (name plus the branch table). The cost per diverged key depends on w exactly as
in section 3: 595-614 B at 100 keys, 453 B at 1,000, 282 B at 10,000. Every branch makes its own path
copies, and nothing is shared between siblings: if a hundred branches all write the same key, the index holds
a hundred copies of its entry and a hundred copies of its path. The other direction is the good one: the
shared base is stored once, which is why 100 branches that each changed 1% of the keys take 3.7% of what
101 full copies would.

The writes of this experiment are 94-100% COW (K does not matter), at 480-610 ns, as in section 2.

## 5. Discarding branches

Times with a plain allocator, median of runs; bytes from the counting pass. After every deletion in every
case the index's live bytes equal exactly what they were before the branch existed (children deleted, `main`
kept) or reach 0 (everything deleted); `checkIndex` passes.

| what is deleted | diverged keys | DELBRANCH | blocks freed | bytes freed | ns per block |
|---|---:|---:|---:|---:|---:|
| undiverged fork | 0 | 15 ns | 0 | 0 | |
| `dev` after 10k writes | 9,956 | 2.31 ms | 25,940 | 2.68 MiB | 89 |
| `dev` after 100k writes | 95,188 | 13.0 ms | 184,385 | 15.0 MiB | 70 |
| `dev` after 1M writes | 632,834 | 45.7 ms | 911,247 | 67.2 MiB | 50 |
| `main` (the parent) instead of `dev`, 1M writes | 632,834 | 45.2 ms | 911,247 | 67.2 MiB | 50 |
| last holder of the 1M-key tree (K = 1, 10 or 100) | | 46-50 ms | 1,308,193 | 100.07 MiB | ~36 |

Deleting the parent or the child of a pair frees the same bytes at the same cost (the owner of the diverged
half is irrelevant: what is freed is what the deleted side alone holds). With 100 branches alive, deleting
`main` first frees 264 B (w = 100) to 271 KiB (w = 10,000), because the branches hold the structure; the
last branch deleted then frees everything. Small deletions are slower per block (92-142 ns at 60 KiB) than
large ones (50 ns): the blocks of a recent path copy are scattered and cold. The synchronous pause is the one
L35 describes: 45 ms for a 67 MiB branch.

## What this means

* **BRANCH is free; divergence is not, and the bill comes in two forms.** Time: for hundreds of thousands
  of uniform writes the branch (and its parent) run at 2-3.5x the unforked cost. Memory: +67% of the index
  after one million writes, linear in the *distinct keys* touched and per branch.
* **The recovery curve is a property of the key distribution.** A workload that rewrites a small hot set
  (Zipf) is mostly in place after ~5,000 writes; one that writes uniformly over the whole keyspace needs
  most of the keyspace to be touched.
* **The cheapest way back to full speed is to drop the other branch**, which costs milliseconds and frees
  exactly what that branch alone held. A fork-experiment-discard pattern pays the penalty only while the
  parent is alive.
* **Cost does not grow with branch count**, only with what each branch writes. 100 mostly-idle branches are
  cheap in memory and in time; 100 heavily writing branches each pay the whole COW price.
* No correctness or accounting defect appeared: index live bytes equalled the census at every snapshot,
  `checkIndex` passed after every memory run, memory returned exactly after every deletion.

Not investigated and not recommended without a decision: reducing the COW write cost (it is the L58 path
copy: 5 allocations and ~100 reference-count increments for one entry) or privatizing a whole subtree at
the first write. Both change the ownership model, which this task excluded.

## How to reproduce

```sh
bench/profile/branch_bench.sh build                      # needs ZIG_GLOBAL_CACHE_DIR in the Cursor sandbox (L16)
bench/profile/branch_bench.sh all bench/profile/results/branch/run3          # about 2.5 minutes
python3 bench/profile/summarize_branch.py bench/profile/results/branch/run3  # writes summary.md
bench/profile/branch_bench.sh all /tmp/quick --quick                         # 100k keys, 3 s, to check the setup
bench/profile/branch_bench.sh run diverge --n 1m --dists zipf --arms base,fork --reps 3   # one question
```

The machine must be idle and on AC power. Harness: `harness/branch_profile.zig` (modes `fork`, `diverge`,
`branches`, `discard`); it links the unmodified `Engine` and reads only `Stats` and `census`.

## How far to trust the numbers

* **Reproducibility.** Two complete runs (`run1`, `run2`, same machine, minutes apart): every
  count and every byte (allocations, bytes, in-place and COW counts, live bytes, malloc bytes, census) is
  **identical** (checked for the update and insert runs, the branch runs and the discard runs); in the
  update run the ns/op of every window of the `base` and `fork` arms is within 6.2% between the two runs
  (median over 5 repetitions), most within 3%; the spread
  columns in `summary.md` are the max/min of the 5 repetitions inside a run.
* **Cold first window.** An earlier version without a warm-up showed 930 ns for the baseline's first 100
  writes (cold caches and a cold allocator) against 150 afterwards, which made the first window useless. All
  arms now apply the same 50,000 in-place warm-up updates before the fork; they change neither shape nor
  size. The 0-100 window is still the noisiest (spread 16-26%).
* **Two allocators, two passes.** Timings use the plain allocator; bytes and block counts come from a
  separate pass with a counting wrapper that calls `malloc_size` on every allocation and free. That wrapper
  makes frees about 2x slower, so no ns figure comes from it (an earlier version that did showed 100 ns per
  block where the plain allocator takes 40-90).
* **Zipf.** The generator is the YCSB (Gray et al.) approximation of Zipf 0.99; compared with the exact
  distribution it produces 1-4% fewer distinct keys (100k keys: 24,941 against 25,236 expected after 100k
  writes; 82 against 82 after 100). Ranks are mapped straight to key ids; placement in the tree is random
  through the hash.
* **What is not covered** is in L78-L81: no server-level BRANCH, one key and value size, one machine, one
  thread, K x w limited to the key count, no chains of forks, no RSS (see below).
* Process footprint (`phys_footprint`) was recorded in the raw `mem` records but is **not used**: the
  allocator keeps freed pages and the census walk allocates, so it does not follow live memory.
