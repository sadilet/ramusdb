# Phase 7 research: branch-to-branch DIFF

> **Phase 7 closed (2026-11-30): DIFF is deferred and not implemented.** Decision and summary:
> [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md). This document is kept as written; its
> recommendations about next phases (7a / 7b) are superseded by that decision.

Research only. No production code, test or build file was changed. The written-up evidence is code
reading of commit `dc0f5e8`, the measurements already in `bench/profile/reports/`, and one analytic
model added for this report ([`bench/profile/model_diff.py`](../../bench/profile/model_diff.py), random
hashes, not an implementation). No DIFF was implemented or timed. The benchmark plan is in
[`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md).

> **Superseded in part (2026-11-29):** the direction was narrowed to a branch's net changes since
> its own fork point. See [`BRANCH_NET_DIFF_RESEARCH.md`](BRANCH_NET_DIFF_RESEARCH.md). The
> traversal and complexity analysis below (sections 2-3) still applies; the public two-branch API of
> section 5.2 and the generic workload list of `DIFF_BENCHMARK_PLAN.md` are replaced there.

Labels used throughout: **[F]** finding, verified in the code or in an existing measurement;
**[M]** model result (shape arithmetic, not timing); **[H]** hypothesis, not verified; **[R]**
recommendation, not a decision.

## 0. Summary

* **[F] DIFF is feasible, read-only and allocation-free.** Positions in the trie are a pure function
  of the key's hash, the shape is canonical, and every branch lives in the same `TrieIndex` with one
  seed and one hash function. So two roots can be walked in lockstep without any alignment step. Two
  equal table pointers, or two equal raw slot words, prove two subtrees identical at that instant,
  because the diff runs atomically under the engine's single-threaded contract. The walk needs no
  heap memory, no `retain` and no reference-count writes.
* **[F] What pointer equality buys is bounded by keys *written*, not keys *changed*.** Every SET
  allocates a new entry even when the value is unchanged
  ([`trie_index.zig:918`](../../src/engine/trie_index.zig#L918)), and every write privatizes its path.
  A no-op rewrite, a write followed by its undo, or the same write made independently on both
  branches all cost DIFF work and produce no output. Equal content with different pointers can only
  be proven equal by walking down to the entries and comparing bytes.
* **[M] For the target workflow (fork from a large base, change a small fraction) the advantage is
  large.** With 1M keys, a DIFF after k distinct written keys reads 393x fewer objects than an
  aligned full comparison at k = 1,000, 50x at 10,000 and 6.8x at 100,000. The advantage is gone
  (1.0x) when every key was rewritten, or when the branches share no structure.
* **[R] Algorithm:** simultaneous aligned descent with pointer/raw-slot skipping. It handles
  entry-vs-subtree by enumerating the subtree and compares buckets as sets. Cost is
  O(visited tables × slots + entries whose pointers differ + value bytes compared + output). It is
  never worse than O(n_a + n_b), and O(1) for identical roots.
* **[R] API:** an internal visitor `Index.diff(a, b, ctx, onChange)` plus `Engine.diff(from, to, …)`,
  and a deliberately small public `DIFF from to [LIMIT n]` that returns the total and up to n
  `[op, key]` pairs, without values.
* **[R] Next phase:** the engineering risk is low and the write path is untouched, so DIFF can be the
  next implementation phase. Split it into 7a (internal algorithm, oracle tests, in-process
  benchmark that can falsify the model) and 7b (RESP command). The product hypothesis is unvalidated
  (section 6). Treat 7b as gated on evidence, not as decided.

## 1. What the implementation gives DIFF

| Fact | Where | Consequence for DIFF |
|---|---|---|
| **[F]** One `TrieIndex` per `Engine`; every branch's `Root` lives in it; seed and hash are fixed at creation | [`engine.zig:46-60`](../../src/engine/engine.zig#L46-L60), [`trie_index.zig:261-270`](../../src/engine/trie_index.zig#L261-L270) | Both roots use the same hash and seed, so a key has the same position in both. Diffing across indexes or seeds would lose this (not a current case). |
| **[F]** 64-bit hash, 5 bits per level, levels 0-12 are tables (level 12 uses 4 bits), level 13 is a bucket | [`trie_index.zig:139`](../../src/engine/trie_index.zig#L139), [`:220-223`](../../src/engine/trie_index.zig#L220-L223) | Recursion depth ≤ 14. The two tables at the same level and prefix index slots by the same fragment. |
| **[F]** Compact tables: `{refs, bits, slots[popcount]}`; slot = tagged pointer, low bit 1 = entry | [`:150-217`](../../src/engine/trie_index.zig#L150-L217) | Union of bitmaps plus two popcount cursors gives a merge-like walk. A raw `usize` compare decides "same child" for tables *and* entries. |
| **[F]** Canonical form: an entry sits as high as possible; a non-root table never holds a lone entry; deletes collapse | [`:16-18`](../../src/engine/trie_index.zig#L16-L18), checked by `checkStructure` [`:1596`](../../src/engine/trie_index.zig#L1596) and by the fresh-build oracle in the ownership fuzz ([`TESTING.md`](../TESTING.md) invariant 5) | The representation does not depend on history (only bucket order does). Equal content means equal bitmaps and slot kinds, so equal-content subtrees never become misaligned (section 2.3). |
| **[F]** Entry = key and value in one allocation; bytes written only in `newEntry`; afterwards only `refs` changes | [`:171-189`](../../src/engine/trie_index.zig#L171-L189), [`:1057-1070`](../../src/engine/trie_index.zig#L1057-L1070) | Entry pointer equality means equal key and value. Different pointers need a key compare and a value `memcmp`. No value hash exists. |
| **[F]** Path copying shares untouched slots verbatim (`copyRetain` copies the raw slot) | [`:242-248`](../../src/engine/trie_index.zig#L242-L248), `insertAt` [`:1105`](../../src/engine/trie_index.zig#L1105), `removeAt` [`:1228`](../../src/engine/trie_index.zig#L1228) | Inside a privatized table, siblings off the written path stay raw-equal to the other branch's slots, so the walk skips them without dereferencing. |
| **[F]** Exclusively owned tables (`refs == 1`) are mutated in place by SET/DEL; the shared suffix is path-copied | `setInPlace` [`:850`](../../src/engine/trie_index.zig#L850), `deleteInPlace` [`:554`](../../src/engine/trie_index.zig#L554) | A diff that runs inside one engine call is safe. A diff that *pauses* between calls while holding borrowed roots is not: tables can be rewritten or freed under it (section 7). |
| **[F]** Every SET makes a new entry, even for an identical value | [`:918`](../../src/engine/trie_index.zig#L918), [`:982`](../../src/engine/trie_index.zig#L982) | Spurious physical divergence (section 3.3). |
| **[F]** No traversal API exists; only the test/measurement walkers `census`, `checkRefcounts`, `shapeDigest`, `physicalDigest`, `checkStructure` | [`:1385`](../../src/engine/trie_index.zig#L1385)-[`:1649`](../../src/engine/trie_index.zig#L1649) | DIFF would be the first production traversal. Their recursion pattern is the template. |
| **[F]** `Root.len` is O(1); `sameVersion` compares root pointers | [`:304-312`](../../src/engine/trie_index.zig#L304-L312) | O(1) fast path for identical roots. Equal `len` proves nothing. |
| **[F]** Engine single-threaded; the server serializes every command behind one mutex | [`engine.zig:21`](../../src/engine/engine.zig#L21), [`server.zig:166-168`](../../src/server/server.zig#L166-L168), L18, L40 | Roots cannot change during a synchronous DIFF. The DIFF's whole duration blocks every client. |
| **[F]** Replies are built in an in-memory `Io.Writer.Allocating`; RESP2 arrays need the count first; the 64 KiB flush threshold applies only *between* commands; the buffer keeps its capacity after sending | [`resp.zig:271`](../../src/server/resp.zig#L271), [`connection.zig:108`](../../src/server/connection.zig#L108), [`server.zig:155`](../../src/server/server.zig#L155) | A large DIFF reply is held whole in memory, needs a count pass or a staging buffer, and leaves the connection's buffer at its peak size (new L93). |
| **[F]** No key enumeration (KEYS/SCAN) | L22, [`commands.zig:5-17`](../../src/server/commands.zig#L5-L17) | Today a client cannot find out what a branch contains or changed. `DIFF(empty-branch, X)` would be a full dump, so a cap is needed. |

## 2. Algorithms

### 2.1 Recommended: aligned simultaneous descent with physical-identity skipping (B0)

```
diff(a: Root, b: Root):
    if a.node == b.node: return                      # includes both empty
    if a.node == null: emitAll(b.node, 0, added); return
    if b.node == null: emitAll(a.node, 0, removed); return
    diffTables(a.node, b.node, 0)

diffTables(ta, tb, level):                           # same hash prefix on both sides
    if ta == tb: return                              # physical identity: skip the subtree
    if level == 13: diffBuckets(ta, tb); return      # sets of entries with one full hash
    for each fragment f in ta.bits | tb.bits (ascending):
        sa, sb = slot of f in ta / tb, or none
        if sa and sb and sa.raw == sb.raw: continue  # same entry or same child table
        diffSlot(sa, sb, level + 1)

diffSlot(sa, sb, child_level):
    none  / any   -> emitAll(sb, added)
    any   / none  -> emitAll(sa, removed)
    entry / entry -> same key ? (value bytes differ ? changed : nothing)
                              : removed(sa), added(sb)
    entry / table -> walk the table: an entry with sa's key is matched (pointer, then key bytes)
                     and value-compared; every other entry is added; no match -> removed(sa)
    table / entry -> mirror image
    table / table -> diffTables(sa, sb, child_level)

diffBuckets(ba, bb): for each entry of ba find the same key in bb (pointer first, then bytes);
                     unmatched in ba -> removed, unmatched in bb -> added, matched -> value compare
```

Why each part is sound:

* **Pointer skip [F].** Two equal table pointers are one piece of memory, so their contents are
  identical *at that instant*. The engine is single-threaded and the server holds the mutex across
  the command, so the instant is the whole DIFF. The argument needs no reference-count reasoning. A
  pointer reached from both roots through different parents has `refs ≥ 2`, which also makes it
  immutable to both writers, but that matters only for a DIFF that is not atomic (section 7).
* **Raw-slot skip [F].** An entry is immutable after `newEntry`, so equal tagged words mean the same
  key and value.
* **Alignment [F].** At every level both sides index the slot by `fragment(hash(key), level)` with the
  same hash. The two tables visited together therefore cover exactly the same key prefix. No sorting,
  rehashing or lookup is needed.
* **Correctness does not depend on canonical form**, only on placement (every entry on its hash path,
  which `checkStructure` verifies). The entry/table case enumerates whatever is there. Canonical form
  is what makes the walk *efficient*: equal content cannot appear under two different shapes.

Memory: recursion ≤ 14 frames for the main walk. `emitAll` and the entry/table enumeration start at
the child level, so total depth stays ≤ 14. No heap allocation, no `retain`, no write to any `refs`.
So DIFF cannot fail with `OutOfMemory`, and it cannot disturb in-place eligibility of later writes.

### 2.2 Logically equal, physically different subtrees

**[F]** These arise from: a SET to the value already stored (new entry, privatized path); SET then
DEL of a new key (shape restored by collapse, tables are new copies); DEL then re-SET of the same
pair; both branches making the same change independently; branches loaded separately with the same
data. Canonical form guarantees the two sides have identical bitmaps and slot kinds. The walk proceeds
in lockstep and finds no structural mismatch. But it cannot stop early, because nothing in a table
summarizes its content. It descends to every entry pair whose pointers differ and compares key and
value bytes. Cost is the size of the physically divergent region, with empty output.

Proving equality without the walk needs content summaries (section 2.5, option C), which this
implementation does not have.

### 2.3 Independently evolved branches and "misalignment"

**[F]** In a B-tree or any structure whose node boundaries depend on insertion history, two branches
that evolved independently are genuinely misaligned. Their nodes cover different key ranges, and a
diff must fall back to a key-ordered merge. This HAMT has a unique representation: a key's position
is fixed by its hash, there is no rebalancing, and the shape of a prefix depends only on the set of
keys under it. Two independently evolved branches are therefore **always positionally aligned**. Only
three local disagreements are possible, and all are handled in `diffSlot`:

1. a slot present on one side only (all keys under that prefix added or removed);
2. an entry on one side, a table on the other: one side has one key under that prefix, the other has
   ≥ 2 (for example A holds `k1` alone; B inserted `k2` with the same fragment, so `makePair` pushed
   `k1`, same entry pointer, one or more levels down). Cost is O(size of that subtree), which is at
   least the output that subtree must produce anyway;
3. two different single entries in the same slot (A has only `k1` under the prefix, B only `k2`).

The one history-dependent part is the **order of entries inside a bucket** (`insertBucket` appends)
[`:1190`](../../src/engine/trie_index.zig#L1190). It is why buckets are compared as sets, as
`shapeNode` already does ([`:1511-1518`](../../src/engine/trie_index.zig#L1511-L1518)).

What independent evolution *does* destroy is physical sharing. Branches that never shared a version,
for example two branches each loaded from an empty fork, have no equal pointers anywhere. Then B0
degrades to B2 below. It is still correct, still aligned and still allocation-free, but it is a full
comparison.

### 2.4 Hash collisions

**[F]** Equal 64-bit hashes end in a level-13 bucket behind a chain of one-slot tables (`makePair`,
[`:1158`](../../src/engine/trie_index.zig#L1158)). The chain is walked like any other tables. Two
differing buckets of sizes b_a and b_b cost O(b_a · b_b) key compares without allocation (pointer
compares first). **[M]** With Wyhash and non-adversarial keys, buckets essentially do not occur: the
model's 1M-key tree has 10 tables at level 7 and none deeper. **[F]** Adversarial keys (L33: fixed
seed 0) can build one large bucket. A DIFF of a changed bucket of b keys is then O(b²). SET into that
bucket is already O(b), so DIFF adds one power of b to an existing L33 exposure. A sort-based bucket
compare (O(b log b)) would need scratch memory. It is not worth it while L33 is open, because a seed
fixes the cause.

### 2.5 Alternatives compared

| | Idea | Cost | Verdict |
|---|---|---|---|
| **B0** | Aligned descent, skip equal tables and equal raw slots | ∝ physically divergent region + output | **Recommended** |
| B1 | Aligned descent, skip equal raw slots but never equal tables | all tables and slots, only divergent entries | Baseline only: isolates the value of table sharing |
| B2 | Aligned descent, no pointer equality at all (byte-compare every entry) | O(n_a + n_b) tables and entries | Baseline: cost of unrelated branches; what B0 degrades to |
| B3 | Enumerate A and `get` each key in B, enumerate B and `get` in A | 2n lookups of ~4.65 tables + entry | Baseline: what a diff without alignment costs; needed only across seeds or indexes |
| A | Per-branch write set (keys written since fork), then compare those keys | memory and work on **every write**, plus a lookup per written key | Rejected: puts cost on the write path the project spent 6.3b-6.4b shaving (L87, L92) and needs a defined fork point; B0 gets the same "touched set" for free from the structure |
| C | Content summaries (per-table digest updated on write, Merkle-style) | hashing every value on write + d digest updates per write + 8 B/table | Not now: would make no-op rewrites and independent identical writes skippable, but it changes the write path and node layout, and a 64-bit digest makes equality probabilistic unless verified |
| D | Skip no-op SETs at write time (compare the value in the `found` case before allocating) | one `memcmp` on SET hits | Not part of DIFF. It would remove one source of spurious divergence and avoid privatizing paths, but it touches the hot path (L87). Re-evaluate only if benchmark D6 and real workloads show no-op rewrites matter |

## 3. Complexity

### 3.1 Bound

Let P be the set of table pairs where the two pointers differ and the prefix exists on both sides,
s(t) the occupied slots of table t, E the entry pairs with different pointers and equal keys, V their
value bytes, S the total size of one-sided subtrees (entry/table and none/any cases), and B the
bucket-pair products. Then

```
work = Σ_{(ta,tb) ∈ P} (s(ta) + s(tb))  +  |E| · (key cmp)  +  V  +  S  +  Σ b_a·b_b  +  output
```

with `work = O(1)` for identical roots and `work ≤ O(n_a + n_b + V)` always. P is the **union of the
root-to-leaf paths of every key whose slot differs physically**. That is bounded above by the keys
written on either branch since their last common physical version, and below by the keys that
logically differ.

The dominant real cost is probably not slot compares, which are sequential 8-byte loads inside a
table already fetched. It is the cache misses on the 2·|P| tables and the dereferenced entries
**[H]**.

### 3.2 Model: 1M keys, k distinct keys written on one branch after a fork

**[M]** `python3 bench/profile/model_diff.py 1000000 1`. It reproduces the measured tree: 308,082
tables against "~308,000" in [`BRANCH_REPORT.md`](../../bench/profile/reports/BRANCH_REPORT.md)
section 2, and a mean path of 4.65 tables against 4.62 measured in
[`COW_REPORT.md`](../../bench/profile/reports/COW_REPORT.md). A second seed agrees within 1%.

| k distinct written | table pairs visited | % of tables | slot compares | % of slots | objects read (both sides) | MB read | aligned full walk / B0 (objects) | (bytes) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10 | 36 | 0.0% | 841 | 0.1% | 92 | 0.02 | 28,437x | 13,222x |
| 100 | 293 | 0.1% | 6,149 | 0.5% | 786 | 0.12 | 3,329x | 1,728x |
| 1,000 | 2,328 | 0.8% | 43,407 | 3.3% | 6,656 | 0.92 | 393x | 229x |
| 10,000 | 16,145 | 5.2% | 221,442 | 16.9% | 52,290 | 5.64 | 50x | 37x |
| 100,000 | 91,978 | 29.9% | 795,802 | 60.8% | 383,956 | 32.6 | 6.8x | 6.4x |
| 300,000 | 186,628 | 60.6% | 1,042,646 | 79.7% | 973,256 | 74.9 | 2.7x | 2.8x |
| 1,000,000 (all) | 308,082 | 100% | 1,308,081 | 100% | 2,616,164 | 209.9 | 1.0x | 1.0x |

The aligned full walk (B2) reads 2.62M objects / 210 MB, mostly entries (2 × 1M × 92 B). At 100k
keys the curve shifts left: 49x at k = 1,000, 6.6x at 10,000 (1% and 10% of the tree). The ratio is
governed by **k / n**, not by k alone.

Two properties the table makes visible:

* Per written key, slot work falls from ~84 slots (k = 10: path of 4.65 tables, upper levels shared
  between paths) to ~8 (k = 100k), as paths overlap. The top three levels are full 32-slot tables, so
  they are saturated after ~1,000 keys.
* Even when 60% of slots are compared (k = 100k), only the written entries are dereferenced. That is
  why the byte ratio stays at 6.4x rather than collapsing.

### 3.3 Scenarios

| Scenario | Nodes examined | Advantage over B2 | Notes |
|---|---|---|---|
| Identical roots | 1 pointer compare | total | **[F]** fresh fork, or a branch nobody wrote |
| Handful of changes (≤ 100) | ≤ ~300 tables, ≤ ~800 objects | 10³-10⁴x **[M]** | Expected µs range **[H]** |
| Thousands (1k-10k) | 2k-16k tables | 50-400x at 1M keys **[M]** | 10x less at 100k keys (k/n) |
| Significant divergence (≥ 10% of keys) | 30-60% of tables | 3-7x **[M]** | Output size starts to dominate the reply |
| Full rewrite / branches loaded separately | everything | none | B0 = B2 |
| No-op rewrites (SET same value), churn (insert + delete), the same change on both sides | as many tables as if they were real changes | as for real changes, but empty output | **[F]** cost follows writes, not changes |
| Both branches written after the fork | union of both sides' paths | as for ~k_a + k_b | **[F]** BRANCH_REPORT "symmetry": writes on `main` privatize the same way |
| Zipf-skewed writes | depends on *distinct* keys only | as for that many distinct keys | **[F]** positions are hashed, so hot keys have no locality in the tree; BRANCH_REPORT: 1M Zipf-0.99 writes touch 223,607 distinct keys against 631,662 uniform |
| Hash collisions | chain tables + b_a·b_b per bucket | normal | **[F]** quadratic only for adversarial buckets (L33) |
| Empty vs non-empty | the non-empty tree, once | none (it is all output) | **[F]** full enumeration |
| Both empty | 1 compare | total | |

### 3.4 When structural sharing helps, precisely

It helps when **the physically divergent fraction is small**. For random keys that means distinct
keys written on either side ≲ 1% of the tree for ≥ 50x, and ≲ 10% for ≥ 5x (from the model). It
does **not** help when the branches never shared a version, when most keys were rewritten, or when
writes are mostly no-ops. Because of no-op writes, a DIFF that returns nothing can still be expensive.

For small datasets it helps in ratio but is irrelevant in absolute terms. A full comparison of a
10k-key configuration is ~26k objects. That is sub-millisecond either way **[H]**, so for such data
DIFF's value is semantic, not algorithmic.

Absolute anchor **[F]**: `release` walks exactly the exclusively owned region, which is close to what
B0 visits on one side. It was measured at 2.31 ms for a branch with 10k diverged keys (25,940 blocks)
and 46-50 ms for a whole 1M-key tree (1.31M blocks), including `free`
([`BRANCH_REPORT.md`](../../bench/profile/reports/BRANCH_REPORT.md) section 5). A read-only DIFF
should be cheaper per object, but it reads two trees. **[H]** Expected magnitudes, to be measured:
µs for ≤ 100 changes, ~1-3 ms for 10k, tens of ms for a full 1M comparison. The last is the L35
pause scale, and it is held under the global mutex.

## 4. Benchmark design

Specified in [`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md). In short: 1M-key base (and 100k),
16 B / 64 B entries plus a value-size sweep. Workloads D0-D13 cover identical, uniform and Zipf
updates, inserts, deletes, mixes, no-op rewrites, churn, two-sided writes, high divergence, unrelated
histories, empty roots, collisions and value sizes, each at k = 10 to 100k. Baselines are B1, B2 and
B3 from 2.5, built as comptime variants of the same function in a generated copy of `trie_index.zig`
(the established 6.3/6.4 pattern). Every run gets an exact oracle check, and the plan pre-registers
the validation and invalidation criteria. The central falsification test: B0 time must follow the
modelled pairs and entries (fit R² ≥ 0.9), and B0 must beat B2 by ≥ 10x at k ≤ 1% of n.

## 5. API and semantics

### 5.1 Internal algorithm (engine level)

```zig
pub const ChangeKind = enum { added, removed, changed };
pub const Change = struct {
    kind: ChangeKind,
    key: []const u8,
    old: ?[]const u8,   // null for added
    new: ?[]const u8,   // null for removed
};
/// Calls `onChange` once per logical difference from `a` to `b`, in unspecified (hash) order.
/// Read-only, no allocation, no reference-count change. Slices are valid only during the call.
/// An error from `onChange` stops the walk and is returned (used for limits).
pub fn diff(self: *const TrieIndex, a: Root, b: Root, ctx: anytype,
            comptime onChange: fn (@TypeOf(ctx), Change) anyerror!void) anyerror!void
```

`Engine.diff(from, to, ctx, onChange)` resolves the names (`BranchNotFound`) and passes the two
roots. A push visitor is enough while DIFF is synchronous. A pull iterator (explicit stack of ≤ 14
frames, still allocation-free) is needed only for a resumable cursor, which is not recommended
(section 7). Values are part of the internal contract because they are free there: the entries are
already in hand.

### 5.2 Public command (server level)

**[R]** `DIFF from to [LIMIT n]`. Reply (RESP2): `[total, [[op, key], …]]` with
`op ∈ {"added","removed","changed"}`, at most `n` pairs, and `total` = number of all differences.

* **Branches, not roots.** Roots are not addressable (no snapshots or version ids, L22), and the
  workflow is phrased in branches. Direction: the changes that turn `from` into `to`.
  `DIFF x x` → `[0, []]` in O(1).
* **Unchanged keys omitted.** "Changed" means equal key, different value bytes. Same-value rewrites
  are not reported.
* **No values in v1.** A value can be 64 MiB (`max_bulk_len`), and old plus new doubles that. Keys
  bound the reply. Clients that need values `GET` them in a pipeline on `USE from` / `USE to`. The
  cost is a race if another client writes in between, which is acceptable for a branch the client
  owns. Open question: the replay use case (6) may want values.
* **Large results.** RESP2 has no streamed arrays (L45, L53: no RESP3), so the count must precede the
  items. Pass 1 counts everything (cost ∝ divergence, no output); pass 2 emits the first n items and
  stops. A server default for n keeps a forgotten `LIMIT` from producing a 1M-item reply. `total`
  tells the client the result was truncated. No cursor.
* **Order** is unspecified (hash order). It is deterministic for one seed and content, except inside
  buckets. Clients sort if they need to.
* **Errors** follow existing commands: `ERR branch 'x' does not exist`; OOM while writing the reply
  drops the connection as today ([`connection.zig:125-127`](../../src/server/connection.zig#L125-L127)).

Deliberately absent: values, cursors, a count-only variant (`LIMIT 0` gives it), three-way or
"since fork" semantics, key patterns, and any Redis compatibility (Redis has no equivalent command).

## 6. Product value, critically

**What DIFF enables that nothing else does [F]:** observation. With no KEYS/SCAN (L22), a client
cannot learn what a branch contains or changed. DIFF is the first primitive that reveals a branch's
contents without knowing the keys in advance.

**Who needs it.** The writer already knows its own writes; a client-side log of issued commands is
free and exact. DIFF is worth more than that log only when:

1. **the observer is not the writer.** Code under test, an agent's opaque tools or scripts, or a
   human or supervisor reviewing an agent's run. This is the strongest case;
2. **writes are not changes.** Code that rewrites everything (cache refill, re-applied config) needs
   to know what actually changed. DIFF gives the right answer here, but at full cost, because
   structural sharing does not help with no-op writes (3.3);
3. **two branches must be compared that the client did not create from each other.**

**Use cases examined:**

| Use case | Assessment |
|---|---|
| AI agent experiments on a branch, supervisor reviews the effect | Plausible fit with BRANCH → MUTATE → DIFF → DISCARD. Unverified: does anyone run agents against a KV store whose state is worth reviewing? |
| Isolated testing (run code on a branch, assert side effects) | Most concrete: "assert the test touched only these keys" is a real need. It needs DIFF against an untouched baseline, which a branch gives for free |
| Configuration changes | Real need, but configs are small: the structural advantage is irrelevant and any store with a dump could do it |
| Cache-state experiments | Weak: caches are rewritten wholesale (no-op writes defeat sharing), and RamusDB has no TTL or eviction |
| Working branch vs. baseline | Only correct as "two-way state difference". If the baseline keeps moving, DIFF mixes both sides' changes. "What did my branch do" needs a frozen baseline branch (an O(1) `BRANCH`, but it pins the baseline's old version as it diverges, BRANCH_REPORT section 3) |

**A tension to flag:** with MERGE out of scope, the result of an experiment is only information. A
client that wants to keep the result must replay it onto another branch with SET/DEL. That replay
needs values. If replay turns out to be the main use, values (or a replay-friendly format) belong in
DIFF. Without them, DIFF is a review tool.

**Evidence needed before building beyond 7a:** (1) one concrete workflow where the observer does not
know the write set; (2) the typical changed fraction k/n and dataset size in it. The structural
advantage exists only for large n and small k/n, so small datasets need no clever algorithm;
(3) whether consumers need values, keys only, or counts; (4) whether baselines move during
experiments; (5) the result-size distribution, which sets `LIMIT`'s default.

**Verdict:** the engineering case is strong (cheap, safe, a natural use of the structure). The
product case is a hypothesis. Nothing in the repository shows a user of the workflow. Building DIFF
does not by itself validate the workflow.

## 7. Memory and lifecycle

* **No retain for a synchronous DIFF [F].** It runs inside one locked `execute`
  ([`server.zig:166-168`](../../src/server/server.zig#L166-L168)), so both roots are stable. Keys and
  values are copied into the reply before the lock is released, as GET does (L17). The callback
  contract must say slices die when the callback returns.
* **No intermediate structures [F].** Stack only, ≤ 14 frames. Nothing like the `AddrSet`s of
  `census`, because a pair of trees aligned by hash needs no visited-set.
* **Read-only [F].** No `refs` writes. A DIFF therefore leaves later writes on both branches as
  eligible for the in-place path as before. Tests can assert this with `physicalDigest`, `Stats` and
  `checkRefcounts`.
* **Reply memory [F].** The whole reply is built in memory under the lock. The 64 KiB flush threshold
  splits only between commands ([`connection.zig:108`](../../src/server/connection.zig#L108)). The
  buffer keeps its peak capacity after sending ([`server.zig:155`](../../src/server/server.zig#L155)),
  so one huge reply pins that memory per connection until disconnect. That is already true for a
  64 MiB GET, and is registered as **L93**. The `LIMIT` default bounds it for DIFF.
* **Lock hold [F]/[H].** A DIFF stalls every client for its duration (L40, L59). Small diffs are
  negligible. A full 1M comparison is expected at the L35 pause scale (tens of ms). The cap bounds
  emission, not the count pass.
* **Why no cursor [F].** A cursor that keeps borrowed roots between commands is unsafe, because the
  owning branch mutates exclusively owned tables in place and frees replaced ones
  ([`:637-668`](../../src/engine/trie_index.zig#L637-L668), [`:936-958`](../../src/engine/trie_index.zig#L936-L958)).
  A snapshot cursor must `retain` both roots, which pins memory. It also sets the retained branch's
  root table to `refs == 2`, so that branch's next write takes the whole-path COW route
  ([`:875-881`](../../src/engine/trie_index.zig#L875-L881)), followed by the fork-recovery penalty:
  3.2-3.5x per write for the first ~10k writes at 1M keys (BRANCH_REPORT section 2, L79). A cursor
  would be a hidden write-performance cost on the branch being inspected. A stateless SCAN-style hash
  cursor avoids the retain but gives no snapshot consistency.
* **Consumers of large results** should use `LIMIT`, read `total`, and narrow the question, for
  example with a frozen baseline so the DIFF contains only their own changes. Streaming arrives only
  with RESP3, which is out of scope.

## 8. Recommendation

* **Algorithm [R]:** B0 (2.1), with entry/table handled by enumeration and buckets compared as sets.
  No production counters: `Stats` layout is performance-sensitive (L87). Counts come from a generated
  instrumented copy, as in 6.3/6.4.
* **Expected complexity:** O(1) for identical roots. Proportional to the union of the written keys'
  paths: 393x / 50x / 6.8x less work than a full comparison at 0.1% / 1% / 10% of a 1M-key tree
  **[M]**. O(n_a + n_b) for unrelated or fully rewritten branches. O(b²) for adversarial buckets.
* **Limitations to accept and document:** cost follows writes, not changes; two-way semantics only;
  the whole DIFF runs under the global lock; the reply is built in memory; order is unspecified.
* **Minimal API:** internal `Index.diff` visitor and `Engine.diff`; public
  `DIFF from to [LIMIT n]` → `[total, [[op, key], …]]`, no values, no cursor.
* **Benchmark plan:** [`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md), pre-registered criteria.
* **Tests (for the implementation phase):** one unit test per `diffSlot` case, level-12 4-bit tables,
  the root's lone-entry table, empty roots and buckets; a model-based check in the ownership fuzz
  comparing `Engine.diff` of random live branch pairs with the model's dictionaries, under all five
  hash configurations; the **replay oracle**: applying `diff(a, b)` to a copy of `a` via SET/DEL must
  give `shapeDigest(b)`; antisymmetry `diff(a,b)` = inverse of `diff(b,a)`; and
  `physicalDigest`, `Stats`, `checkRefcounts` unchanged by a DIFF.
* **Implementation risks:** rare shapes (entry/table across a `makePair` chain, buckets, level 12);
  lock pauses on large diffs; reply memory; users reading "changed" as "written", or a two-way diff
  as "my changes"; reply-format lock-in once clients depend on it; benchmark artifacts (warm caches
  right after mutation, address locality from build order, L87-type process modes). Risk to existing
  write performance is low: DIFF is new, read-only code off the write path.
* **Next phase [R], for decision:** DIFF is a reasonable next phase: 7a internal algorithm, tests and
  in-process benchmark, which can falsify the model; 7b the RESP command, after 7a's numbers and
  after the open questions in 6 (values, default limit) are decided. Whether to proceed is not
  settled by this report.
* **Do not implement now:** MERGE; three-way or since-fork DIFF and fork-point tracking; cursors or
  streamed replies; KEYS/SCAN; values in the reply (open question); content digests (2.5 C);
  write-time no-op detection (2.5 D); per-branch write sets (2.5 A); diff across indexes or seeds;
  off-lock or parallel DIFF; RESP3.

## Appendix: evidence index

* Code: [`src/engine/trie_index.zig`](../../src/engine/trie_index.zig) (layout 136-248; get 316; set
  paths 346, 800-997; delete paths 516-749, 1003; insertAt/makePair/insertBucket 1105-1211;
  removeAt 1228-1307; walkers 1385-1649), [`src/engine/engine.zig`](../../src/engine/engine.zig),
  [`src/engine/index.zig`](../../src/engine/index.zig), [`src/server/`](../../src/server/).
* Measurements: [`BRANCH_REPORT.md`](../../bench/profile/reports/BRANCH_REPORT.md) sections 2, 3 and
  5 (308k tables, privatization, Zipf distinct keys, release timings);
  [`COW_REPORT.md`](../../bench/profile/reports/COW_REPORT.md) (per-level path shape: 4.62 tables,
  117.6 slots).
* Model: [`bench/profile/model_diff.py`](../../bench/profile/model_diff.py) (`python3
  bench/profile/model_diff.py 1000000 1`, ~6 s); seeds 1 and 7 agree within 1%.
* Register: L17, L18, L22, L33, L35, L40, L45, L53, L59, L79, L87, L93 in
  [`LIMITATIONS.md`](../../LIMITATIONS.md).
