# Phase 6.4: DEL on a branch that shares structure — where the cost goes, and what is avoidable

Question: does DEL on a branch that shares HAMT structure with another branch have an optimization
opportunity comparable to the shared-suffix SET of Phase 6.3b, or a different one?

**Investigation only. Production code (`src/`) was not changed.** Everything below was measured on generated
copies of `src/engine/trie_index.zig` (`harness/make_experiment_del.py`) with `harness/del_cow_profile.zig`, plus a
reference arm running the real `Engine.del`. Raw records: `results/delcow/`. Setup as in `BRANCH_REPORT.md` and
`COW_REPORT.md`: 16 B keys, 64 B values, Apple A18 Pro, Zig 0.17.1 `ReleaseFast`, libc malloc, one thread, AC power.

## 1. Executive summary

* **Yes, DEL is a worthwhile target, for the same reason SET was.** A DEL whose path holds a shared table below an
  exclusively owned root falls back to the persistent `delete` plus `release(old root)`. The fallback rebuilds the
  **whole** root-to-leaf path, copying and retaining about 100-112 sibling slots. It then tears down the
  exclusive prefix it has just replaced, with up to 97 release calls and 3 frees, and it hashes and walks the key
  twice. Phase 6.3b removed exactly this waste from SET; DEL still has all of it (L62, L83).
* **The biggest bottleneck is copying and retaining the exclusively owned upper tables, then releasing their
  old versions.** It is not traversal, allocation by itself, or reclamation. Time follows slots copied:
  `ns = 182 + 3.70 x slots` (R^2 = 0.978 over 24 cells; SET in Phase 6.3: `146 + 3.4 x slots`).
* **A shared-suffix DEL removes most of it.** The prototype is fused (one hash, one walk), `noinline`, and about
  60 lines. It mutates the exclusive prefix in place and runs the unchanged persistent `removeAt` only from the
  first shared table down. At 1M keys (base → prototype, ns per DEL, medians of 5):

| DEL of existing keys on a fork, `main` alive | production logic | shared-suffix prototype | unforked in place |
|---|---:|---:|---:|
| first 1,000 DELs after the fork | 568 ns, 960 B, 4.25 allocs | **341 ns, 347 B, 1.92 allocs** (1.66x) | 206 ns |
| after 10,000 writes | 583 ns, 868 B, 3.88 allocs | **244 ns, 140 B, 1.06 allocs** (2.39x) | 184 ns |
| after 100,000 writes | 433 ns, 538 B, 2.58 allocs | **165 ns, 71 B, 0.65 allocs** (2.62x) | 177 ns |
| after 1,000,000 writes | 211 ns, 126 B | **177 ns, 68 B** (1.19x) | 178 ns |
| draining all 1M keys from a fresh fork | 297 ns, 314 B, 1.80 allocs | **150 ns, 64 B, 0.73 allocs** (1.98x) | 193 ns |
| 100,000 DELs from a fresh fork (10% batch) | 532 ns, 710 B | **195 ns, 103 B** (2.73x) | 187 ns |

  Zipf 0.99: 1.66x / 1.89x / 2.14x / 2.29x / 1.92x / 1.38x at the same stages. On a 100k-key tree the speedup
  is 2.65x to 3.45x in the first 10k DELs. A repeat run (`run3`) gives the same ratios within 0.2x.
* **There is one DEL-specific effect that SET does not have.** When the shared suffix collapses into a single
  entry (canonical form), the prototype stores that entry into the exclusive parent and **allocates nothing**.
  That is 30% of all DELs at 100k writes after the fork. Each costs 112 copied slots, 4 allocations and 961 B in
  production, against 0.1 slots, 0 allocations and 1 B in the prototype.
* What the prototype does **not** change:
  * the final tree contents (identical digests);
  * the other branch (physically untouched);
  * live bytes and memory reclaimed (identical net bytes per DEL in every cell);
  * the in-place share of DELs;
  * the first DEL on a fork whose root is still shared (0.1-0.6% of the DELs in a window).

  Misses on a shared path gain only 4-13 ns.
* **Correctness evidence for the prototype** (section 6.4):
  * differential fuzz against the production fallback, 4 hash configurations, with a physical branch-isolation
    witness;
  * OOM sweeps at every allocation point;
  * a directed test of the rare multi-level collapse ("climb") for depths 1-10;
  * 6 of 6 valid mutants caught;
  * exact refcount and live-byte audits at 1M keys in every cell.
* **Recommendation: proceed with an integration experiment (Phase 6.4b)** under the gates of section 6.3.

## 2. Current DEL architecture

### 2.1 Execution path

1. `cmdDel` (`src/server/commands.zig:107`) runs under the server's global mutex (`src/server/server.zig:167`) and
   calls `Engine.del(session.current(), key)`.
2. `Engine.del` (`src/engine/engine.zig:132`) calls `Index.tryDeleteInPlace(&b.root, key)`. On `.removed` or
   `.absent` it returns. On `.ineligible` it calls `Index.delete(b.root, key)` (persistent) and
   `Index.release(b.root)`, then stores the new root. "Existed" is decided by comparing `len`.
3. `tryDeleteInPlace` (`src/engine/trie_index.zig:501`) works in four phases:
   * **walk, read-only:** it proves `refs == 1` on every table from the root down and records a `PathStep`
     (`node`, `pos`, `n`) per level. The **first table with `refs != 1`, at any level including the root,
     returns `.ineligible`** (`:513-516`). An absent key is `.absent` only along an exclusive path.
   * **plan, read-only:** `shrink`, `replace` (collapsed entry stored into an ancestor), `entry` (climbing), or
     `empty`.
   * **one allocation:** at most one, for `shrink`.
   * **infallible apply:** survivors are *moved* (no retain), vanished tables are freed, and the removed entry
     is released once.
4. Fallback `delete` → `removeAt` (`:873`, `:1098`). It hashes again and walks from the root again, recursing to
   the key. Each level returns a `Removal`:
   * `.not_found`;
   * `.empty`;
   * `.entry` (canonical collapse: a non-root table left with one entry hands it up, `:1126`, `:1138`);
   * `.node`: a fresh table. `withoutSlot` / `replaceSlot` / `removeBucket` **allocate a copy at every level of
     the path** and `copyRetain` every other slot.

   Then `release(old root)` (`:283`, `:954`) decrements the old root. If the branch was its only owner, the
   counter reaches zero, so the old root and every exclusive table below it on the path are freed. That
   decrements each of their slots once more, undoing the retains of the copy. The cascade stops at the first
   shared table (`refs` 2 → 1).

### 2.2 Behaviour by ownership

| path state | today | what is allocated / copied / released |
|---|---|---|
| all exclusive | in place (`tryDeleteInPlace`) | 0 or 1 table (shrink), slots moved; the removed entry is released (freed unless another version holds it) |
| root shared (fresh fork, first DEL) | `delete` + `release` | a full path copy; the release only decrements the root |
| exclusive prefix of `k` tables, then shared | `delete` + `release` | a **full** path copy (`k` exclusive tables copied and retained needlessly), then `release` frees those `k` old tables and decrements all their slots |
| absent key, shared path | `delete` + `release` | 0 allocations, but a second hash and walk, plus one root retain/release pair |

There is **no** fast path for a shared suffix, and **no** reuse of the exclusive prefix on the fallback. The
in-place path is the only ownership-aware code (L62). Compare `setConsuming` / `setBelowShared` (`:670`, `:850`),
which since 6.3b mutate the exclusive prefix and path-copy only from the first shared table.

### 2.3 Refcounts and OOM

* Retains happen only in `copyRetain`: one per copied slot, on a table or an entry. Releases happen in
  `release` → `releaseNode`, plus `releaseEntry` for the removed entry on the in-place path.
* On a fork the removed entry is shared with `main`, so DEL **frees nothing of the data**. The fork's memory
  grows: +346 B per DEL in the first window, falling to −71 B at 1M writes, when the fork's paths are
  private.
* OOM atomicity:
  * The in-place path does its only allocation before writing.
  * The persistent path builds the new version before anything is released (`removeAt` allocates bottom-up
    and on error releases what it built, `:1117-1120`). `Engine.del` releases the old root only after `delete`
    succeeded.
  * An OOM in `tryDeleteInPlace` returns the error instead of falling back (L63b).

## 3. Benchmark methodology

* **Harness:** `bench/profile/del_cow_bench.sh` builds `harness/del_cow_profile.zig` against three modules, as
  Phase 6.3 did:
  * the unmodified `Engine` (arm `prod`);
  * a counting copy of `trie_index.zig` (operation counters of `make_instrumented.py`; counts only);
  * a timing copy without counters.

  The copies contain the production code verbatim plus the experiment and a read-only probe. All patches are
  anchored on exact source strings, so a changed production file makes the generator fail.
* **State:** `main` holds N keys (1M; also 100k). `dev` is forked, then receives W0 writes while `main` stays
  alive and untouched. The writes are uniform or Zipf 0.99 SET updates through the production `setConsuming`
  (`--warm set`), or DELs of W0 distinct keys (`--warm del`). Then a window of M DELs runs on `dev`. Hits are
  distinct existing keys: uniform order, or Zipf first-occurrence order (hot keys first). Misses are
  never-inserted keys. W0 ∈ {0, 1k, 10k, 100k, 300k, 1M}. M = clamp(W0/4, 1,000, 20,000), or 100k and 1M for
  the batch and drain runs.
* **Arms:**
  * `solo`: no fork, exclusive in-place DEL;
  * `prod`: real `Engine.del`;
  * `base`: the copy running production logic;
  * `suffix`: the copy running the experiment;
  * `solo_exp`: no fork, DEL through the experiment's entry point; this checks the exclusive hot path (L87).

  Every arm rebuilds the same state for every repetition. Five repetitions are interleaved with the arm order
  rotating; reported values are medians with the min-max range.
* **Metrics:**
  * ns per DEL (batched);
  * allocations, bytes, frees and freed bytes per DEL (exact, from `Stats`);
  * in the counting copy: slots copied, table and entry retains, release calls and hashes per DEL, grouped by
    `k` (leading exclusive tables of the path) and by collapse depth;
  * path shape and privacy per level;
  * per-DEL timestamps by class (`bykt`, quantized by the 41.7 ns clock);
  * after every counted window, an audit: `checkRefcounts` (exact counts; live bytes equal reachable bytes),
    `checkStructure` on both roots, shape digests of `dev` (must equal between base and suffix) and of `main`
    (must never change), and live bytes.
* **Runs:**
  * `run1` is the reported full suite.
  * `run2` was contaminated by two XProtect scanners at 85% CPU each and is kept but not used.
  * `run3` is a clean repeat of the main timing table and the drain. Its absolute times are 10-20% higher in
    every arm, the unchanged `solo` included, which is session drift (L55); its ratios match `run1`.

## 4. Results

### 4.1 Path shape (1M keys)

| level | 0 | 1 | 2 | 3 | 4 | 5 |
|---|---|---|---|---|---|---|
| tables on path (reach) | 1 | 1 | 1 | 1 | 0.62 | 0.03 |
| slots | 32 | 32 | 32 | 20.1 | 2.5 | 2.0 |
| private after 10k writes | 100% | 100% | 100% | 26% | 3% | 0% |
| private after 100k writes | 100% | 100% | 100% | 95% | 22% | 17% |

Canonical collapse on DEL: 61.4% of DELs only shrink a table, 37.5% collapse one table, 1.1-1.4% collapse two,
and 0.04% collapse three or more. A collapse that climbs over an *exclusive one-slot* ancestor is rare: 0-45 per
20k-DEL window, and 2,699 of 1M (0.27%) in the full drain.

### 4.2 Exact per-DEL counts, base → prototype (1M keys, uniform, warm by SET)

| W0 (M) | slots copied | table retains | release calls | allocs | bytes | frees | hashes |
|---|---|---|---|---|---|---|---|
| 0 (1k) | 112.1 → 40.1 | 100.1 → 28.3 | 75.1 → 1.0 | 4.25 → 1.92 | 960 → 347 | 2.33 → 0.01 | 1.99 → 1.00 |
| 1k (1k) | 111.3 → 26.3 | 99.4 → 14.8 | 88.4 → 1.0 | 4.22 → 1.47 | 954 → 230 | 2.77 → 0.01 | 1.99 → 1.00 |
| 10k (2.5k) | 99.5 → 14.0 | 88.9 → 5.4 | 87.2 → 0.9 | 3.88 → 1.06 | 869 → 140 | 2.95 → 0.13 | 1.88 → 1.00 |
| 100k (20k) | 55.5 → 1.1 | 49.5 → 0.3 | 51.7 → 0.5 | 2.58 → 0.65 | 538 → 71 | 2.54 → 0.60 | 1.49 → 1.00 |
| 300k (20k) | 33.6 → 0.2 | 30.0 → 0.0 | 31.5 → 0.3 | 1.82 → 0.62 | 354 → 68 | 2.16 → 0.96 | 1.30 → 1.00 |
| 1M (20k) | 6.9 → 0.0 | 6.2 → 0.0 | 6.5 → 0.1 | 0.86 → 0.61 | 126 → 68 | 1.82 → 1.58 | 1.06 → 1.00 |
| drain 1M (1M) | 29.9 → 0.8 | 26.9 → 0.3 | 28.0 → 0.3 | 1.80 → 0.73 | 314 → 64 | 1.80 → 0.73 | 1.28 → 1.00 |

Entry retains barely move: 12.3 → 12.1 at W0 = 0, which is the copy of the shared 20-slot level-3 table. That
part is inherent (L84). Warming by DEL instead of SET gives the same picture: at W0 = 100k, 59.4 → 1.0 slots and
574 → 73 B.

**By class** (`counts.txt` groups; `k` = exclusive prefix length, `c` = tables vanishing by collapse):

* `k = 3` (3 exclusive tables, shared from level 3): the base always shows **97 release calls and 3 frees**.
  Those are 1 + 3 × 32 slots, the exclusive prefix being taken apart right after it was copied. The prototype
  shows 1 release call and 0 frees. Slots copied go from 112.5 to 19.5.
* `k = 4`, collapse (`k4c1`, 29.8% of DELs at W0 = 100k): base 112 slots, 4.0 allocs, 961 B, 106 release calls.
  Prototype: 0.1 slots, **0.0 allocations, 1 B**, 1 release call. The shared level-4 pair table collapses into its
  entry, which is stored into the exclusive level-3 table. This is the DEL-specific gain.
* `k = 4`, no collapse (`k4c0`): the shared level-4 table loses one slot. The prototype copies one 1-slot table
  (1.0 alloc, about 120 B); the base copies the whole path (2.2 allocs, 405 B, partly in place).

### 4.3 Latency (ns per DEL, medians of 5; min-max in `results/delcow/run1/summary.md`)

| 1M keys, warm by SET | W0 = 0 | 1k | 10k | 100k | 300k | 1M |
|---|---|---|---|---|---|---|
| uniform: solo / prod / base / **suffix** | 206 / 560 / 568 / **341** | 206 / 570 / 581 / **283** | 184 / 594 / 583 / **244** | 177 / 446 / 433 / **165** | 166 / 381 / 337 / **172** | 178 / 211 / 211 / **177** |
| uniform base/suffix (run3 repeat) | 1.66x (1.85x) | 2.06x (1.92x) | 2.39x (2.33x) | 2.62x (2.64x) | 1.96x (2.05x) | 1.19x (1.08x) |
| zipf: solo / prod / base / **suffix** | 198 / 570 / 563 / **338** | 191 / 523 / 522 / **276** | 170 / 494 / 480 / **224** | 161 / 417 / 411 / **179** | 161 / 318 / 310 / **162** | 150 / 222 / 215 / **156** |
| zipf base/suffix (run3 repeat) | 1.66x (1.61x) | 1.89x (1.86x) | 2.14x (2.16x) | 2.29x (2.01x) | 1.92x (1.86x) | 1.38x (1.39x) |

Other workloads (base → suffix, solo):

* **100k keys, uniform:** 372 → 140 (2.65x), 360 → 104 (3.45x), 309 → 97 (3.18x), 134 → 106 (1.25x) at
  W0 = 0 / 1k / 10k / 100k; solo 106-120. Zipf: 2.64x / 3.64x / 2.50x / 1.50x.
* **Warm by DEL (1M keys):** 570 → 358 (1.59x), 564 → 226 (2.49x), 460 → 138 (3.34x), 359 → 131 (2.73x) at
  W0 = 0 / 10k / 100k / 300k.
* **Batch of 100k DELs from a fresh fork:** 532 → 195 (2.73x). **Drain of all 1M keys:** 297 → 150 (1.98x;
  run3 2.09x).
* **Misses (absent keys, 1M):** 68 → 65, 76 → 63, 60 → 56, 46 → 50 ns at W0 = 0 / 10k / 100k / 1M; solo 44-50.
  The prototype saves the second hash and walk and the root retain/release: 4-13 ns, and nothing at W0 = 0,
  where the root is shared and both arms take the fallback.

Against the unforked DEL, the prototype runs at 1.66x of solo in the first 1,000 DELs and 1.33x at 10k. From
100k on it is at or below solo (0.93x-1.04x): on a fork the removed entry is not freed, so a DEL there is cheaper
than an exclusive one.

**Fidelity of the copy:** `prod` against `base` is 0.88x-1.14x in time over all 30 cells (0.98x-1.13x at 1M
keys). Allocations, bytes and frees are identical in every cell. Speedups are therefore stated as suffix against
base inside the same copy; the prod/suffix ratios are in the `summary.md` tables and are within the same band.

### 4.4 Reclamation and memory

Net live bytes per DEL are **identical** between base and prototype in every cell:

| W0 | 0 | 10k | 100k | 1M | drain |
|---|---|---|---|---|---|
| net live B/DEL | +346 | +122 | −4 | −71 | 0 |

Final live bytes are equal too (for example 108,048,624 B after the 10k window). The base's 614-747 freed
B/DEL are **churn**: the exclusive tables it has just replaced. The prototype frees 0.01-0.13 blocks per DEL in
the early windows, because it never replaces them. Discarding the branch afterwards frees exactly what it holds
in both arms (same structure).

### 4.5 What dominates

`ns = 182 + 3.70 x slots copied` (R^2 = 0.978, rmse 22 ns, 24 cells of base and suffix, both distributions, all
stages at 1M keys). Allocations, frees and release calls move together with slot copies (a path copy produces
all of them), so, as in Phase 6.3, I do not split the slope between copy, retain, allocation and release.

**Traversal and hashing are small:** a miss on an exclusive path costs 44-50 ns, and the extra hash and walk of
the fallback 4-13 ns. **Reclamation is not a cost driver on a fork:** the entry is not freed there. Collapse is
cheap in the prototype (0 allocations) and expensive in the base only because the base copies the path above it.

By path class (`bykt`, means; single-op times are quantized by 41.7 ns):

| class | base | prototype |
|---|---|---|
| `k = 3` | 475-512 ns | 168-190 ns |
| `k = 4` shared | 518-606 ns | 5-46 ns |
| fully in place (both arms run the same in-place logic) | comparable (single-digit to about 150 ns; quantized) | comparable |

## 5. Optimization hypotheses (ranked)

| # | hypothesis | evidence | expected benefit | applies when | risk | status |
|---|---|---|---|---|---|---|
| **H1** | **Shared-suffix DEL**: on the first shared table *below* the root, run `removeAt` from it with the hash already computed and store the result into the exclusive parent: a table goes into the slot; a collapsed entry goes into the first ancestor that keeps it (climbing over exclusive one-slot tables, which are freed); then drop the parent's reference to the shared table | prototype measured (section 4) | 1.6x-2.7x (1M keys, first 300k writes after a fork; 1.2x-1.4x once 90%+ of DELs are in place) and 2.6x-3.5x (100k keys); 2x on a full drain; −64% to −87% bytes per DEL; release calls from 75-97 to 1 | root exclusive, some table below it shared: every shared-path DEL on a fork except the very first one | collapse and climb logic; refcount transfer of the borrowed entry; statistics on OOM (section 6.2) | **recommended** |
| H1a | (part of H1) the collapse-into-exclusive-parent case is allocation-free | `k4c1`: 4.0 → 0.0 allocs, 961 → 1 B, about 560 → 6 ns | the largest per-DEL win; 30% of DELs at mid-divergence | shared leaf table with 2 slots, one entry sibling (37.5% of DELs collapse) | climb path is rare (0.27%) and needs directed tests | comes with H1 |
| H2 | Single hash and single walk on a shared-path **miss** (no second walk, no root retain/release) | 4-13 ns, ≤ 1.19x | small | misses below an exclusive root | none beyond H1 | comes with H1; not worth doing alone |
| H3 | Special-case the shared **root** (first DEL on a fresh fork) | one DEL per fork (0.1% of the first 1,000-DEL window); the whole path is shared, so there is nothing to skip | negligible | first DEL per fork | — | **not recommended** |
| H4 | Remove what H1 leaves: the first ~10k DELs still cost 1.3x-1.7x of solo because the shared 20-slot level-3 table (12 cold entries) must be copied once | entry retains 12.3 → 12.1 at W0 = 0; L84 | bounded by about 40-130 ns per DEL in the early windows | early after a fork | needs an ownership-model change (edit tokens, subtree privatization): out of scope | not recommended now |
| H5 | Prefetching sibling refcounts / another allocator | not measured for DEL; no effect for SET (`COW_REPORT.md` section 4) | none expected | — | — | not tested |

The exclusive (unforked) DEL is outside this question. It costs 180-210 ns at 1M keys and was not investigated
here (L61).

## 6. Recommended experiment

### 6.1 The smallest next step

The prototype is already the minimal isolated experiment: fused, `noinline`, single call site, no new data
structure. The next step is to **integrate it behind the same contract**, mirroring 6.3b:

* `Index.deleteConsuming(*Root, key) !bool` becomes the walk of `tryDeleteInPlace` with a `comptime` mode. In
  `.consume` mode, a shared table below the root hands over to a `noinline fn deleteBelowShared`, which is the
  prototype's `expDeleteBelowShared`. `tryDeleteInPlace` keeps its specialization and cannot reach the new case.
* A shared root keeps the persistent `delete` + `release` (H3).
* `Engine.del` calls `deleteConsuming`.
* `delete`, `removeAt`, `release`, the node layout, reference counting and the ownership rule (`refs == 1` from
  the root down) stay as they are.

Expected impact, from the measurements above: forked DEL windows 1.6x-2.7x faster at 1M keys during the first 300k writes after a fork, 1.2x-1.4x afterwards
(2.6x-3.5x at 100k keys), a full drain about 2x, and bytes per DEL −64% to −87%. Memory, contents and the other branch stay
identical, and exclusive DEL and GET should be unchanged.

The integration gap should be smaller than SET's 6.3 → 6.3b gap, because this prototype already avoids the
second hash and walk. It is still an estimate: 6.3b showed that code generation of the hot path can shift
results (L87).

### 6.2 Risks

1. **Climb logic.** Moving the collapsed entry over exclusive one-slot ancestors and freeing them happens in
   0.27% of DELs and almost never in a random fuzz: 4 times in 11 runs of 100k operations. It must be covered by
   directed shapes. The harness's `hashDirected` builds them for depths 1-10.
2. **Borrowed entry.** The `.entry` result is borrowed from the shared table. The slot that stores it must
   `retainEntry` **before** the shared table is released (mutant "no retainEntry" is caught as
   `RefcountMismatch`).
3. **`.empty` below the root** is unreachable in a canonical tree: a non-root subtree holds at least 2 entries.
   It never occurred in any run (`exp_empty = 0`). The prototype returns `.ineligible`, having written and
   allocated nothing, and the fallback handles it. Keep this, or assert it and document it like L63c.
4. **Statistics on OOM.** The prototype increments `in_place_delete_fallbacks` before the fallible `removeAt`.
   Integration must count only after success; the OOM tests compare counters (cf. L86). A new `suffix_deletes`
   counter is needed.
5. **The exclusive hot path.** With the experiment entry point, exclusive DEL measured 209 → 198 ns
   (1M uniform), 205 → 210 (zipf), 121 → 116 and 111 → 122 (100k), and misses 51 → 53 ns. That is 15 reps each,
   with overlapping interquartile ranges and both signs, so no effect is claimed. The `bykt` in-place rows hint
   at +5-15 ns but are clock-quantized. L87 shows that inlining into the production function can change this,
   so the integrated build needs its own control (6.3b method: a build with the call made unreachable).
6. **L63a still applies:** a single-holder `Root` assumption. `Engine.del` remains the only caller.

### 6.3 Verification plan (the gates of 6.3b, applied to DEL)

| gate | content |
|---|---|
| full suite | `zig build test` in Debug and ReleaseSafe (267 today) plus a new `src/tests/suffix_del_test.zig` |
| directed cases below a shared table | shrink (`.node`); collapse into an exclusive parent; climb over 1..k exclusive one-slot tables (directed hash); bucket of 3 (`.node`) and of 2 (`.entry`) below a shared table; miss below a shared table; shared root (fallback). For each: exact allocation and free counts, the other owner's `physicalDigest` bit for bit, `checkRefcounts`, `checkStructure` |
| OOM | every allocation point of every case, as in `suffix_set_test.zig`. After each failure: digest, node and `len` of every root, live bytes and allocations, root references and **all** counters unchanged; then the same DEL succeeds. The engine-level random-failure fuzz of `ownership_test.zig` runs through the new path |
| differential | `deleteConsuming` against `delete` + `release` on two indexes, up to 6 roots, 64-bit / 12-bit / 3-bit / collide-all hashes; at engine level the reference-model fuzz of `ownership_test.zig` (five hash configurations) with a coverage assertion "at least one suffix delete" (skip collide-all, as L88b) |
| ownership tiers | `zig build test-ownership` quick / regular / stress |
| mutation survey | at least the 6 mutants of this phase (section 6.4) plus: `errdefer` / ordering, `refs >= 2` assertion removed, counter before the fallible step |
| benchmarks | `del_cow_bench.sh build --src <baseline>` vs the working tree. Arm `prod` gives before/after, and the copy arms must reproduce section 4. Also `index_bench.sh ab del` (7 runs, 100k and 1M) for the exclusive rows, with a control build if exclusive DEL moves by more than noise (L87). Live bytes and census must be equal to the baseline |
| format | `zig fmt --check src` |

### 6.4 Evidence already collected for the prototype (`results/delcow/run1/selftest.txt`, ReleaseSafe and ReleaseFast)

* **Differential fuzz:** 11 runs. Per run, 100,000 operations (25,000 for the two runs on the counting copy) of
  SET, DEL (one in eight of a never-inserted key), fork and drop over up to 6 roots. Key spaces 300, 3,000 and
  40,000. Hashes: 64-bit Wyhash, 10-bit, 3-bit, and collide-all.
  * Every 97 steps: equal shape digests and lengths, `checkStructure` and `checkRefcounts` on both sides.
  * Every DEL: equal "existed" results.
  * Every 5th DEL on small key spaces: the `physicalDigest` of every other version is unchanged (isolation
    witnessed 7,961-8,032 times per run).
  * Leak-free at the end.
  * Experiment coverage: 66,869 `.node`, 4,819 `.entry`, 4 climbs and 110,169 misses below a shared table.
    Collide-all reaches none (the tree is one chain, as in L88b).
* **OOM sweep:** 8 runs of 400 DELs on a forked, partly diverged index, failing each DEL at its 0th, 1st, ...
  allocation until it succeeds. 187-1,837 induced failures per run, the deepest at allocation 13. After every
  failure, all roots are physically unchanged, and so are live bytes and allocations, root references and the
  outcome counters; refcounts are exact.
* **Directed climb:** depths 1-10 (and 3 on the counting copy). Base and experiment agree; exactly one climb over
  `d` tables; `main` physically unchanged.
* **Mutants:** 6 of 6 valid mutants caught: no `retainEntry`, no release of the shared table, no climb, `len`
  not updated, vanished tables not freed, `refs == 2` accepted as exclusive. One first version of the `len`
  mutant did not compile and is not counted.
* **At scale:** in all 25 audited cells (uniform and Zipf, warm by SET and by DEL, misses, 100k keys, drain),
  `checkRefcounts` and `checkStructure` pass. The `dev` digest is identical between base and prototype, and the
  `main` digest is the same value in every cell (`dbca0a07a05e2b5` at 1M keys, the value Phase 6.3 recorded).
  Live bytes are identical.

## 7. Files changed

All are new, benchmark-only, and outside `src/`. No production code, build file or test was modified.

| file | why |
|---|---|
| `bench/profile/harness/make_experiment_del.py` | generates `bench/build/profile/trie_index_del_{count,time}.zig` (git-ignored): the production file verbatim, plus the counters of `make_instrumented.py` (count copy only), plus the experiment (`tryDeleteSuffixExp`, an anchored copy of `tryDeleteInPlace` with the hand-over; `expDeleteBelowShared`) and the probe `delPathInfo`. **Temporary experiment code, never compiled into the product** |
| `bench/profile/harness/del_cow_profile.zig` | the harness: modes `counts`, `time`, `bykt`, `selftest` (differential fuzz, isolation witness, directed climb, OOM sweep). Benchmark-only |
| `bench/profile/del_cow_bench.sh` | `build` / `run` / `all`, like `cow_bench.sh` |
| `bench/profile/summarize_del_cow.py` | tables and the cost fit from a run directory |
| `bench/profile/results/delcow/` | raw records: `run1` (reported), `run2` (contaminated, kept), `run3` (repeat), `README.md` |
| `bench/profile/reports/DEL_COW_REPORT.md` | this report |
| `LIMITATIONS.md` | L83 updated (prototype measured, stays open); L89 added (caveats of this harness); phase log entry |

## 8. How far to trust the numbers

* Counts, bytes, allocations, frees, digests and live bytes are exact and deterministic: the same seeds give the
  same values, `prod` equals `base` in every cell, and the allocations, bytes and frees of all 48 timing cells
  are identical between run1 and run3.
* Timings are medians of 5 interleaved repetitions (3 for the drain). The 1,000-DEL windows are short and have
  ranges of 10-30%, with single outliers up to 1,698 ns (base, 100k keys, W0 = 100k) and 716 ns (suffix, warm by
  DEL, W0 = 0). These are why medians are reported. The claimed ratios of 1.6x-3.4x exceed the interquartile
  spread of every cell. The 1M-write stage (1.08x-1.39x) and the miss rows (≤ 1.19x) are near the noise and are
  reported, not claimed.
* The copies differ from the `Engine` in code layout. `prod` was 0.98x-1.13x of `base` here (a closer agreement
  than Phase 6.3's 3-17%).
* Not covered: other key and value sizes, Linux, other allocators, multiple threads, the server level (the global
  mutex and RESP overhead dilute any engine-level gain; not measured), and DEL while several forks hold the
  same tables (only one other holder, `main`, in the timing runs; the fuzz uses up to 6 roots).

## 9. Final recommendation

**Proceed with an implementation experiment: integrate the shared-suffix DEL (H1) in `Engine.del` as Phase
6.4b**, as specified in section 6.1, and accept it only if every gate of section 6.3 passes. The 6.3b ones are
the minimum: the exclusive DEL rows must stay within noise, with a control build if they do not.

Do not pursue H2-H5 separately. H2 comes with H1 for free. H3 has nothing to remove. H4 needs an ownership-model
change. H5 had no effect on SET.

## 10. Phase 6.4b: the shared-suffix DEL in the real `Engine.del`

Everything in this section was measured on the **production** `Engine` of the integrated working tree against
the commit before it (`60fe821`, built from `git archive`), not on the prototype. Same machine and settings as
above. Sections 1-9 remain the investigation; the production claims are the ones here.

### 10.1 What was changed

* `Engine.del` calls the new `Index.deleteConsuming(&root, key)` instead of `tryDeleteInPlace` followed by
  `delete` + `release`. It returns `.removed` or `.absent`, never `.ineligible`.
* `deleteConsuming` and `tryDeleteInPlace` are the same walk, `deleteInPlace(root, key, comptime mode)`: one
  hash, one walk, the unchanged ownership proof (`refs == 1` on every table from the root down) and the unchanged
  in-place removal for an exclusive path. Only at the first table with `refs > 1`, and only in `.consume` mode,
  does it hand over to `noinline fn deleteBelowShared`, the prototype's `expDeleteBelowShared` with three
  production changes:
  1. **Counter ordering.** `in_place_delete_fallbacks` (and the new `suffix_deletes`) are incremented only
     after the fallible `removeAt` has succeeded. The prototype counted before it (L89b). Mutant M9 of the
     survey (count first) is caught by the OOM test.
  2. **Shared root.** A shared root table goes through `deleteWholePath`: `removeAt` from the root, then
     `releaseNode(old root)`. That is what `delete` + `release` did, without taking and dropping a root
     reference around it (as for SET, L86). `.entry` cannot come back at level 0 (`unreachable`, as in
     `delete`).
  3. **Non-canonical `.empty` below the root.** Instead of `.ineligible`, this also takes `deleteWholePath`.
     Nothing has been written or allocated at that point; with an exclusive root, the release frees the old
     prefix exactly as `delete` + `release` would. It is unreachable for canonical trees (L91).
* Unchanged: `Index.delete`, `removeAt`, `release`, `tryDeleteInPlace`'s behaviour and counters, SET
  (`setConsuming`, `setBelowShared`), the node layout, reference counting and the ownership rule.
* `Stats.suffix_deletes` is new and appended as the **last** field, so every existing counter keeps its
  offset (section 10.5).
* `tryDeleteInPlace` keeps its `.in_place_only` specialization (`mode` is comptime), so it cannot reach the
  new code.

### 10.2 Correctness gates (final code)

| gate | result |
|---|---|
| `zig build test`, Debug and ReleaseSafe | 284 / 284 in both (267 before; +17 in `src/tests/suffix_del_test.zig`); no existing test or expectation was changed |
| `zig build test-ownership` quick (Debug), regular and stress (ReleaseSafe) | 12 / 12 in each tier; the engine-level reference-model fuzz (five hash configurations, random allocation failures, frozen-branch witness) now also asserts that at least one suffix delete happened (not for collide-all, as for SET, L88b) |
| directed structural cases (`suffix_del_test.zig`) | shrink below a shared table (1 allocation, 0 frees); the shared suffix collapsing into the exclusive parent (0 allocations, 0 frees); **collapse climbing over 1..11 exclusive one-slot tables into the root** (0 allocations, exactly `d` frees, the result equal to a tree built from scratch); a collapse that stops at the first ancestor keeping the entry; a bucket of three below a shared table (13 allocations); a bucket of two collapsing inside the suffix (1 allocation); misses (0 allocations, nothing changed); a shared root, including its last entry and a miss; the exclusive path entirely in place. Each checks the other owner's version bit for bit (`physicalDigest`), `checkRefcounts`, `checkStructure` and that no root reference moved |
| OOM | every allocation point of all 8 cases (the deepest makes 13 allocations). After every failure, the following are unchanged: physical digest, root node and `len` of the writer; the other owner bit for bit; live bytes and allocations; root references; **every** DEL counter. The same DEL then succeeds |
| differential | `deleteConsuming` against the old `tryDeleteInPlace` / `delete` + `release` logic, up to 6 roots, 64-bit (small and large key pools), 12-bit, 3-bit and collide-all hashes. Every DEL agrees on its result; shape digests, lengths, structure, exact refcounts, live root references and live bytes agree every 25-100 steps; a physical isolation witness on every other root after every DEL (small pools) |
| branch lifecycle (engine) | a fork deleting a third of the keys; a branch sharing that fork's root; heavy SET on it; deletes on both; repeated deletes (misses); dropping a branch; draining a branch and a new fork completely. Contents checked against a model, `main` physically unchanged throughout, `checkIndex` at every stage |
| mutation survey | 15 deliberate bugs in the new code (`results/del/phase64b/mutation_survey.py`): skipped or doubled release of the shared table; `len` not updated (suffix route and whole-path route); no reference for the collapsed entry; no climb; climbed-over tables not freed; entry stored at the wrong level; `refs == 2` accepted as exclusive; counter before the fallible step; `suffix_deletes` not counted; shared table released before the suffix is built; old root not released; whole-path route skipped; a miss reported as removed. **15 / 15 caught by `zig build test`** on the first integrated version and again on the final code (`mutation_survey.txt`, `mutation_survey_final.txt`) |
| `zig fmt --check src` | clean |

### 10.3 Benchmark method

* **DEL before/after:** `results/delcow/phase64b/run_ab.sh`, `del_cow_profile` arms `prod` (`Engine.del` on a
  fork, `main` alive) and `prod_solo` (`Engine.del`, no fork). Passes in the order new, base, base, new; 5
  repetitions per cell (3 for the batch and the drain). Pooled medians, with the range of the per-pass medians.
  Both binaries link the same generated copies, so the copy arms `base` / `suffix` are identical code in every
  pass; in the final passes they agree to 1.01x / 0.995x, i.e. no pass drift.
* **Exclusive-DEL gate:** `rot_excl.sh` and `rot_probe.sh`. base / new / ctl (ctl = the final tree with the
  `deleteBelowShared` call made unreachable, valid only unforked) and an experimental `probe` variant, in
  rotating order, each call building its state afresh. 30 repetitions per run; pooled over the two final-code
  runs.
* **Independent harnesses:** `index_bench.sh ab del` and `ab set`, 7 alternating runs at 100k and 1M keys.
* **SET/GET controls:** `results/phase64b-controls/` (rotation of base / new / ctl, a layout ablation, and an
  identical-machine-code test).
* **Reclamation audit:** `--audit 1` on the `prod` arms. Outside the timed window, `Engine.checkIndex`, live
  bytes, the census, and what `deleteBranch("dev")` frees.
* Raw records are listed in `bench/profile/README.md`. Results of the first integrated version (before the
  `Stats` field was moved) are kept under `pre-adjustment/` and `*-pre-adjustment/`.

### 10.4 Results: DEL on a fork (`prod`, final code)

ns per DEL, before → after, with speedup; bytes and allocations per DEL are exact and identical in every pass:

| 1M keys, warm by SET | W0 = 0 (first 1,000 DELs) | 1k | 10k | 100k | 300k | 1M |
|---|---|---|---|---|---|---|
| uniform ns | 656 → 382 (1.72x) | 618 → 309 (2.00x) | 644 → 255 (2.53x) | 485 → 199 (2.44x) | 381 → 207 (1.84x) | 263 → 226 (1.16x) |
| uniform B / allocs | 960 → 347 / 4.25 → 1.92 | 954 → 230 / 4.22 → 1.47 | 868 → 140 / 3.88 → 1.06 | 538 → 71 / 2.58 → 0.65 | 354 → 68 / 1.82 → 0.62 | 126 → 68 / 0.86 → 0.61 |
| Zipf 0.99 ns | 590 → 376 (1.57x) | 557 → 320 (1.74x) | 509 → 242 (2.10x) | 430 → 204 (2.10x) | 334 → 183 (1.83x) | 234 → 159 (1.47x) |

| other scenario | before → after | B / allocs per DEL |
|---|---|---|
| 100k keys, uniform, W0 = 0 / 1k / 10k / 100k | 433 → 155 (2.79x), 423 → 114 (3.69x), 341 → 103 (3.32x), 133 → 125 (1.06x) | 782 → 199 / 3.70 → 1.48 at W0 = 0 |
| 100k keys, Zipf, same stages | 2.81x, 2.95x, 2.90x, 1.69x | |
| 1M keys, warm by DEL, W0 = 0 / 10k / 100k / 300k | 649 → 388 (1.67x), 584 → 262 (2.23x), 480 → 184 (2.61x), 374 → 169 (2.21x) | |
| 100,000 DELs from a fresh fork (10% batch) | 575 → 218 (2.64x) | 710 → 103 / 3.28 → 0.83 |
| draining all 1M keys from a fresh fork | 319 → 171 (1.87x) | 314 → 64 / 1.80 → 0.73 |
| misses on a fork, W0 = 0 / 10k / 100k / 1M | 88 → 80, 95 → 73, 77 → 69, 60 → 63 (1.10x, 1.30x, 1.13x, 0.95x) | 0 / 0 |
| index harness: sustained DEL on a fork (10% batch), 100k / 1M | 411.1 → 110.1 (3.73x), 607.9 → 218.7 (2.78x) | 683 → 66 B, 710 → 103 B |
| index harness: first DEL on a fork of a fully shared root, 100k / 1M | 257.0 → 252.5, 582.2 → 609.9 (0.98x, 1.05x; spreads 14-64%) | unchanged: 3.81 / 4.25 allocs |

Against the prototype (section 4), the integrated engine reproduces the bytes and allocations **to the byte**
in every cell. Its speedups are in the same range: for example 2.53x against 2.39x at W0 = 10k, and 1.87x
against 1.98x on the drain.

**Reclamation and memory** (`audit_compare.md`, 18 cells: uniform and Zipf, warm by SET and by DEL, the drain,
forked and unforked). Live bytes are **identical** between before and after, and equal to the census. The
blocks and bytes freed by deleting the fork afterwards are identical too (for example 184,938 blocks /
15,668,568 B after 100k writes, 890,716 / 68,934,232 B after 1M). After the drop, live memory is exactly the
1M-key `main` (104,931,080 B) in every cell. `checkIndex` passes everywhere.

### 10.5 Regression analysis

**Unforked (exclusive) DEL, the hard gate.** The sources disagree, so all of them are listed.

| source | what it shows |
|---|---|
| interleaved gate, pooled over 2 runs, 60 repetitions per cell (`gate_pooled.md`) | new / base: 1.009 (100k uniform), 1.083 (100k Zipf), 1.070 (1M uniform), 1.053 (1M Zipf), 1.011 (1M miss); ctl / base 0.994-1.030; the IQRs of base and new overlap in every cell |
| ABBA passes (`compare.md`) | `prod_solo` 0.83x-1.06x per cell, median 0.93x, with the identical copy arms at 1.01x / 0.995x |
| index harness (`del/phase64b-ab`) | exclusive hit / miss / drain / allocation window 0.89x-1.05x (100k) and 0.91x-1.04x (1M), spreads 5-230% |
| earlier rotations of the first integrated version | 1.006-1.036 (`pre-adjustment/rot`, `rot2`) |

**Investigation:**
* The control (`ctl`, the call unreachable) sits between base and new.
* The `probe` variant removes the call to the shared route from the exclusive walk entirely: it walks like
  `tryDeleteInPlace`, then re-walks for shared paths. It was **not** faster on exclusive DEL (1.038 / 1.063 /
  0.925 / 0.979 against new's 1.033 / 1.108 / 0.980 / 0.948 in the same rotation). It was 3-8% slower on
  forked DEL, so it was not adopted.
* Allocations, frees and bytes of the exclusive path are identical in every cell; the work done is the same.

**Verdict:** no consistent, attributable regression, but one cannot be excluded either. **A cost of up to
about 8% (up to about 17 ns) on an exclusive DEL hit is possible**; misses are within 1%. Recorded as L92.

**SET and GET.** The `set` harness's 1M-key row "UPDATE existing (Engine.set, exclusive, in place)" was
1.30x-1.54x slower with the new code in most experiments. The SET code is unchanged. Investigation:
* The control build with the call unreachable showed it too (pre-adjustment).
* A layout ablation reproduced it on the **pre-6.4b code plus only an unused `Stats` field** inserted where 6.4b
  first put `suffix_deletes` (177.6 against 130.1 ns). With the field appended last instead, the build ran
  unimodally at 138.7 ns, so the field was moved to the end.
* The final build later ran slow again (177.2 ns). Its machine code and data are **byte-identical** to that
  ablation build (same `__text` and data hashes), and three builds with that identical code measured 257 /
  208 / 257 ns in one rotation (`rot_path`, a noisy session).
* In the `del` harness binary the same exclusive UPDATE got **faster**: 170.7 → 103.7 ns at 1M.

So the mode is not determined by the code: it is the process-level effect of L87.

Every other SET/GET row (final `set` ab, 100k / 1M) is within its spread:

| row | 100k | 1M |
|---|---|---|
| GET hit | 1.01x | 1.02x |
| GET miss | 0.94x | 0.98x |
| `tryUpdateInPlace` | 1.00x | 1.04x |
| `trySetInPlace` | 1.01x | 1.05x |
| exclusive UPDATE | 0.99x | (see above) |
| exclusive INSERT | 1.09x | 1.00x |
| INSERT, in place | 1.02x | 0.97x |
| INSERT, sustained on a fork | 1.00x | 1.12x\* |
| INSERT, after dropping the fork | 1.03x | 0.91x |

Allocations are identical in every row.

**Branch creation, discarding and the server** were not benchmarked in this phase. `createBranch` and
`deleteBranch` are unchanged code; dropping a diverged fork frees exactly the same blocks and bytes as before
(10.4).

### 10.6 Measurement problems of my own, and exclusions

* `run2`-style contamination: none in the final runs. Load averages were 1.9-2.9 (the editor and Claude Code
  running), the laptop on AC power and charging. `rot_path` ran with a VS Code renderer at about 50% CPU; its
  absolute times are inflated and only its internal comparison is used.
* The first `audit-*.txt` files were corrupted: three harness invocations were redirected into one file, and the
  harness writes stdout positionally from offset 0, so later runs overwrote earlier ones. Re-run into one file
  per invocation (`audit-*-{main,wdel,drain}.txt`). Every other result file was written by a single
  invocation, or through a pipe, and is unaffected.
* The first large-pool differential test asserted more than 50 suffix deletes but produced 20 (a test-design
  error, not a defect). The run was lengthened to 10,000 operations; the threshold was not lowered.
* Shell slips that did not touch results: `zsh` does not word-split `$v` (two build loops and one tier loop were
  re-run by hand).

### 10.7 Recommendation

Phase 6.4b is integrated. Every correctness gate passes on the final code. DEL on a branch that shares structure
is 1.6x-2.6x faster at 1M keys during the first 300k writes after a fork, and 2.8x-3.7x at 100k keys, with
64-87% fewer bytes. Memory and reclamation are identical. The open point is L92: a possible cost of up to about
8% on exclusive DEL hits, which this machine cannot resolve any further (process-level timing modes, L87). A
Linux run with pinned cores and performance counters would be the way to settle both L87 and L92.
