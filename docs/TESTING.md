# Testing

Two layers: the **everyday suite** (`zig build test`, 284 tests) and the **ownership
verification** (`zig build test-ownership`, 12 tests, three tiers) that checks the persistent HAMT,
reference counting, copy-on-write and in-place mutation against a reference model.

## Commands

```sh
# everyday: all tests, ownership verification at the quick tier
zig build test                                   # Debug, ~2.5 min (testing.allocator is slow)
zig build test -Doptimize=ReleaseSafe            # ~15 s including compilation

# ownership verification only
zig build test-ownership                         # quick   (default)  Debug 16-20 s
zig build test-ownership -Dtier=regular -Doptimize=ReleaseSafe   # CI: ~4 s (13 s with compile)
zig build test-ownership -Dtier=stress  -Doptimize=ReleaseSafe   # ~2 min

# knobs (any tier)
#   -Dseed=N          run only seed N (fuzz and sweep)
#   -Dops=N           operations per run (the sweep too, and it is quadratic: keep it small)
#   -Dcheck-every=N   full verification every N operations (default depends on the tier)
#   -Dfuzz-log=true   one summary line per seed on stderr
```

| Tier | Fuzz seeds x ops | Check every | Sweep seeds x ops |
|---|---|---|---|
| quick | 5 x 2,000 | 25 | 5 x 50 |
| regular | 50 x 6,000 | 50 | 25 x 150 |
| stress | 400 x 40,000 | 200 | 100 x 300 |

Regular under Debug takes about 5 min: use ReleaseSafe for it. Debug and ReleaseSafe are both
supported and both pass; the quick tier runs in both inside `zig build test`.

### Replaying a failure

A failing run prints the seed, the hash configuration, the step and the last step at which a full
check passed, plus the command to replay it:

```sh
zig build test-ownership -Dseed=S -Dops=N -Dcheck-every=1
```

The seed fixes the hash configuration (`seed % 5`: Wyhash, 12-bit, 10-bit, 3-bit, all-colliding),
the key-pool size and the operation mix. The operation stream does not depend on `-Dcheck-every`
(verification draws from a separate generator), so `-Dcheck-every=1` finds the exact step.

## What the ownership verification checks

Engine level: random `SET`, `DEL`, `BRANCH`, `DELBRANCH` over 12 branch names, plus `GET`,
freezing a branch, and five kinds of erroneous commands with exact expected errors. Four op-mix
profiles (fill, drain, churn, mixed) change every 100-500 operations. `USE` is session state in
the server, not an engine operation; `commands_test.zig` covers it.

Invariants verified at every check:

1. **Model equality.** Every key of the pool in every live branch has exactly the model's value
   (or is absent); `dbsize` and `root.len` equal the model's count; the branch list equals the
   model's.
2. **Exact refcounts.** `checkRefcounts` (via `Engine.checkIndex`): every table's and entry's
   `refs` equals the number of reachable parent slots plus root owners; live bytes and live
   allocations in `Stats` equal what is reachable from the roots.
3. **One owner per branch.** `liveRootRefs == number of branches`.
4. **Structure** (`checkStructure`): every entry sits where its hash puts it (re-hashed), no
   non-root table holds a single entry (canonical collapse), buckets hold at least two entries with
   one hash and no duplicate key, level-12 bitmaps use 4 bits, no reachable object has `refs == 0`,
   `len` matches.
5. **Shape equals a fresh build** (the oracle): the model's contents inserted from scratch in a
   random order into a separate index have the same `shapeDigest` as the branch. This detects a
   mutation path that leaves wrong tables (for example a missing collapse) even when lookups work.
6. **Frozen branches never change.** A branch that is never written after its creation (or after a
   `freeze`) keeps the same root pointer and the same `physicalDigest` (addresses, bitmaps, raw
   slots, entry bytes) and `shapeDigest`, whatever happens to its siblings, parents and children,
   including when it stops being shared.
7. **Failed operations change nothing.** After an allocation failure the physical digest of every
   branch, live bytes, live allocations, live root refs and the branch count equal their values
   before the operation, and verification passes. A run that induced a failure but got a success
   is rejected.

Other tests: `verify_digest_test.zig` (digests equal across histories, sensitivity of the digests,
bucket order ignored, witnesses catch writes through a non-owned alias, `checkStructure` accepts all
shapes and rejects bad ones, alignment regression); the **allocation sweep** (a short random script
is replayed with the n-th allocation failing, for every n); the **scripted frozen-branch scenario**
(fork a branch, diverge, drop parents, thin out the original, in all five hash configurations).

Coverage is asserted for runs of 1,500+ operations: in-place update, insert and delete, both
fallbacks, branch/delete/freeze, witness checks, oracle builds and at least one induced failure
all happened (and, except for the collide-all hash, at least one shared-suffix write and at least
one shared-suffix delete).

`suffix_set_test.zig` (14 tests, in the everyday suite) covers `Index.setConsuming`, the engine's SET: exact
allocation accounting and which objects stay in place for every structural case below a shared table (update,
free slot, split, bucket append, update in a bucket) and for a shared root, the other owner's version bit for bit
(`physicalDigest`), failure at every allocation point of every case, regained exclusivity, differential runs
against the persistent `set` + `release` with several hash functions including forced collisions, and an
engine-level fork scenario.

`suffix_del_test.zig` (17 tests, in the everyday suite) covers `Index.deleteConsuming`, the engine's DEL
(Phase 6.4b): exact allocation and free accounting and which objects stay in place for every structural case
below a shared table (shrink; the shared suffix collapsing into an exclusive parent; a collapse that climbs over
1..11 exclusive one-slot tables into the root; a collapse that stops at the first ancestor keeping the entry; a
bucket of three that shrinks and a bucket of two that collapses inside the suffix; misses), a shared root
(including its last entry, and a miss), the exclusive in-place path, the other owner's version bit for bit
(`physicalDigest`), failure at every allocation point of every case with every DEL counter compared (the
deepest case makes 13 allocations), regained exclusivity and memory, differential runs against the
`tryDeleteInPlace` / `delete` + `release` logic it replaced with a physical isolation witness on the other
roots (64-bit, 12-bit, 3-bit and collide-all hashes), and engine-level fork and branch-lifecycle scenarios.
A mutation survey of 15 deliberate bugs in the new code (`bench/profile/results/del/phase64b/`) was caught
in full by `zig build test`.

## Allocator-failure coverage and limits

Covered: a failure at every allocation of a short script (`Engine.init`, `SET` insert/update,
split, `DEL` collapse, `BRANCH`, fallbacks) for five hash configurations; random failures (0-5
allocations ahead, 8% of operations) inside the long fuzz.

Not covered (L75): two independent failures in one operation; success after a failure within one
operation (`FailingAllocator` fails every later allocation until disarmed); allocations outside the
engine's allocator; registry map growth except through `BRANCH`.

## What the earlier suite did not check

The 242 earlier tests already included model-based runs, OOM at every allocation point of the
index, and `checkRefcounts`. What they lacked:

- **No structural oracle.** Contents and refcounts were checked, not that the shape is the one a
  fresh build produces (a lost collapse is invisible to lookups).
- **No physical witness.** A write that reaches a version it does not own, without freeing or
  corrupting anything, was undetectable (mutant M25).
- **Few seeds, fixed forever** (L27); no way to ask for more or to replay one.
- **No allocation failure inside engine-level multi-branch scripts**, only at the index level.
- **Key placement was never re-verified** from the keys (`checkStructure`).
- **Memory was tested only on allocators that over-align**, which hid the alignment defect (L72).

## Defect found

L72: tables were allocated with the alignment of a 4-byte header but read through `usize` slots.
It never failed on libc or `DebugAllocator` (they round up), and panics on an arena or
`FixedBufferAllocator`. Fixed with `node_align = .of(Slot)`; regression test written first and
confirmed failing on the old code. The sweep-length assertion that failed once during the first
stress run was a test bug (bound too tight), not an engine defect.

## Mutation survey (manual, L77)

Each mutant was applied alone to the ownership code, both suites were run (ReleaseSafe, quick tier;
old suite = the 242 earlier tests), and the code was restored byte for byte. Nothing is left in the
source.

| # | Mutation | Old suite | New suite |
|---|---|---|---|
| M1 | in-place insert/update: `refs > 2` instead of `!= 1` | caught | caught |
| M2 | in-place insert/update: only the root is checked | caught | caught |
| M3 | in-place delete: root not checked | caught | caught |
| M4 | in-place delete: only the root is checked | caught | caught |
| M5 | `BRANCH`: missing retain | caught | caught |
| M6 | `BRANCH`: double retain | caught | caught |
| M7 | `DELBRANCH`: no release | caught | caught |
| M8 | set fallback: no release | caught | caught |
| M9 | delete fallback: double release | caught | caught |
| M10 | COW: entry slots not retained | caught | caught |
| M11 | COW: child-table slots not retained | caught | caught |
| M12 | persistent delete: collapsed entry not retained | caught | caught |
| M13 | in-place delete: no collapse | caught (1 test) | caught |
| M14 | in-place delete: extra survivor ref | caught | caught |
| M15 | in-place delete: removed entry not released | caught | caught |
| M16 | in-place insert: old table leaked | caught | caught |
| M17 | in-place split: displaced entry keeps its old ref | caught | caught |
| M18 | in-place set: old entry not released | caught | caught |
| M19 | in-place insert: `len` not updated | caught | caught |
| M20 | release: children not released | caught | caught |
| M21 | in-place insert/update: one-slot chains unchecked | caught | caught |
| M22 | in-place delete: one-slot chains unchecked | caught | caught |
| M23 | persistent delete: no collapse | caught | caught |
| M24 | in-place delete: root table leaked | caught | caught |
| M25 | no-op-write shortcut: skip the root sharing check when the value is identical (memory-safe, logically invisible) | **survived** | caught (frozen-branch witness) |
| M26 | control: bucket order changed, contents identical | survived | survived (expected) |

Old suite: 24 of 25 real mutants. New suite: 25 of 25. M26 shows the digests are not stricter than
the logical content.
