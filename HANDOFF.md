# RamusDB: session handoff

Snapshot for a fresh session. Last updated 2026-11-30 at commit `dc0f5e8`, with the
closed Phase 7 research uncommitted on top (listed below).
Read `CLAUDE.md` first, then this file, then verify against the repository.

## Project

Experimental in-memory key-value database in Zig (0.17.1) built around cheap,
independently writable branches. Each branch is a root of a persistent,
reference-counted HAMT; `BRANCH` retains the source root and copies nothing.
A RESP2 server (`zig build server`, port 6380) speaks to `redis-cli`.
Overview: [README.md](README.md).

## Current state

- Phases 1-5b done; Phase 6 sub-phases 6.1, 6.2, 6.3, 6.3b, 6.4, 6.4b done.
  The latest completed implementation phase is **6.4b** (shared-suffix DEL in `Engine.del`).
- **Phase 7 (branch net DIFF) is closed as a research phase.** DIFF is deferred and not
  implemented; nothing in `src/`, `build.zig` or production tests changed. Uncommitted:
  `docs/research/` (12 files incl. `README.md` index and the decision record),
  `bench/profile/` Phase 7 scripts and harnesses (`*netdiff*`, `*archstudy*`, `*ledger*`,
  `model_diff.py`), `bench/profile/results/{netdiff,archstudy}/`, edits to `LIMITATIONS.md`,
  `bench/profile/README.md` (one table row) and this file.
- Recorded 6.4b gates (LIMITATIONS log, not re-run here): `zig build test` 284/284 Debug and
  ReleaseSafe; `test-ownership` 12/12 all tiers; `zig fmt --check src` clean; mutants 15/15.

## Architecture (where to look)

- `src/engine/trie_index.zig`: the Zig-native persistent refcounted HAMT, the
  in-place and shared-suffix mutation paths, `Stats`, digest/structure checkers
  (test-only).
- `src/engine/index.zig`: the index contract (root ownership, borrowed vs owned
  roots, OOM guarantees). Read this before touching ownership code.
- `src/engine/engine.zig`, `branch.zig`: branches; `Engine.set` calls
  `setConsuming`, `Engine.del` calls `deleteConsuming`.
- `src/server/`: RESP2 server (`resp`, `connection`, `session`, `commands`,
  `server`); all commands serialized behind one mutex.
- `src/tests/`: test files; each must be registered by hand in `src/main.zig`
  (and verification files also in `src/ownership_tests.zig`) — L23.
- `bench/`: server suite (`ramusbench.py`, C client `bench/client/rbench.c`);
  `bench/profile/`: in-process harnesses, scripts, reports, raw results.
- Not built or tested, kept for reference: `vendor/hamt`, `legacy/` (L37).

## Critical constraints

- Ownership rule: every owner holds exactly one reference and releases it once;
  input roots are borrowed. Exclusively owned tables on a write path are mutated
  in place; the first shared table and everything below it is path-copied.
- A write must never change another branch (verified by physical digests in
  `ownership_test.zig`).
- On `OutOfMemory` nothing changes and nothing leaks (tested at every
  allocation point).
- Engine is single-threaded (L18); `get` slices are valid only while the root is
  held (L17).
- `setBelowShared` and `deleteBelowShared` are `noinline` on purpose: inlining
  `setBelowShared` slowed the exclusive UPDATE by ~30% (L87).

## Recent completed work

| Commit | What |
|---|---|
| `dc0f5e8` | `HANDOFF.md` and the session-handoff rules in `CLAUDE.md` |
| `b414dce` | Graphify skill and `graphify-out/` |
| `bd716fb` | Phase 6.4b benchmarks and results |
| `0df0863` | Phase 6.4b: shared-suffix DEL in `Engine.del` (base for A/B: `60fe821`) |
| `cbc8c4a` | Phase 6.3b benchmarks and results |
| `99c8f16` | Phase 6.3b: shared-suffix SET in `Engine.set` |

Measured (A18 Pro, 1M keys): SET on a fork 1.76x faster over the first 1M writes;
DEL on a fork 1.6x-2.6x faster over the first 300k writes, 64-87% fewer bytes.

## Settled decisions

- libhamt replaced by the Zig-native HAMT (Phase 5b, option F).
- In-place UPDATE / DEL / INSERT for exclusively owned paths: adopted.
- Shared-suffix SET (6.3b) and DEL (6.4b): adopted, with L87 and L92 open.
- Write prefetch and an alternative allocator: no effect, not pursued (6.3).
  Smaller fan-out: only modeled, not recommended.
- Server is RESP2 only; no persistence, auth or RESP3 (L45, L46, L53).

## Branch net DIFF (Phase 7, closed): decision

Recorded in [PHASE7_DIFF_DECISION.md](docs/research/PHASE7_DIFF_DECISION.md) (authoritative;
index of all Phase 7 documents and artifacts: [docs/research/README.md](docs/research/README.md)).
- If DIFF is ever implemented, **origin root (A)** is the preferred architecture.
- The per-branch **net-change ledger (B / B') is rejected** in its measured form.
- Origin root is **not approved** for production; **DIFF is deferred** (no demonstrated
  product need); **Phase 7b is not approved or scheduled**. Revisit only with a concrete use
  case (the decision record lists what would then apply).

Findings behind it (measured on generated prototypes; one non-idle laptop; details in the
reports, not repeated here):
- A: correct (oracle fuzz, injected OOM, 10/10 mutants); pins paths only when both sides
  diverge or a parent is deleted; write cost 1.00x on a fork, transient losses where the fork
  version stays shared (up to ~1.6x early, 1.04-1.11x over 1M writes); DIFF cost follows
  written paths, so cancelled changes cost like real ones. The 7a unforked-DEL gate window
  (+6.2% / +6.6%) measured 1.023x in a later session: inconclusive.
- B / B': correct and atomic (35.9k injected OOM failures, sweep, 12/12 mutants), ownership
  counts identical to the control; but every derivative's writes cost 1.5-1.8x, persistently;
  B's map made revert churn up to 19.6x, B' (array map) fixes churn only; DIFF 9-22x faster
  than A; 43-71 B per changed key even when A pins nothing; needs new index API.
- Provisional semantics, if revisited: DIFF only on derivatives, `[kind, key]`, LIMIT +
  `more`, no total. No SCAN/KEYS exists (L22).

## Open issues

Verified as open in [LIMITATIONS.md](LIMITATIONS.md) (statuses there are
authoritative):

- **L87** / **L92**: possible residual cost up to ~10% (exclusive UPDATE, 1M keys,
  after 6.3b) / ~8% (exclusive DEL hits, after 6.4b). Unresolved; IQRs overlap.
- **L79**: after a fork, uniform writes stay on the COW path for long (L84: inherent).
- **L59**: server contention on the global command mutex (~62% parked at 8 clients).
- **L93** (DIFF research, code reading only): a connection's reply buffer keeps its peak
  capacity until disconnect (`server.zig:155`).
- **L94** (new, 7a, verified): production binaries write stdout/stderr positionally;
  appending (`>>`) to a file overwrites it from offset 0. Fix: `initStreaming`.
- Others open: L20 (branch names unvalidated), L22 (no enumeration/merge/diff; pre-existing,
  closure note added), L23 (manual test registration), L33 (hash flooding, fixed seed), L42
  (no graceful shutdown), L77 (mutation survey is manual).

Hypotheses, not verified: a Linux run with pinned cores and performance counters could
settle L87 and L92 (`DEL_COW_REPORT.md` 10.7); the first-writes privatization cost (L84)
is a further candidate (`COW_REPORT.md`).

## Next agreed task

None agreed. Phase 7 is closed; the next task is **not** Phase 7b (not approved, not
scheduled; DIFF deferred). Open suggestions from earlier reports, none agreed: L87 / L92
(a pinned-core Linux run), L84, the L94 fix.

## References

- [README.md](README.md): overview, benchmark snapshot, COW write cost.
- [LIMITATIONS.md](LIMITATIONS.md): register (L1-L94) and per-phase log.
- [docs/MEMORY.md](docs/MEMORY.md): memory ownership and invariants.
- [docs/SERVER.md](docs/SERVER.md): commands, RESP support, server design.
- [docs/TESTING.md](docs/TESTING.md): test tiers, replay, mutation survey.
- [bench/README.md](bench/README.md), [bench/profile/README.md](bench/profile/README.md):
  benchmark suites and methodology.
- Reports in `bench/profile/reports/`: `UPDATE_REPORT.md`, `DEL_REPORT.md`,
  `SET_REPORT.md`, `BRANCH_REPORT.md` (6.2), `COW_REPORT.md` (6.3, 6.3b in
  section 10), `DEL_COW_REPORT.md` (6.4, 6.4b in section 10).
- [docs/research/README.md](docs/research/README.md): Phase 7 index; decision in
  [PHASE7_DIFF_DECISION.md](docs/research/PHASE7_DIFF_DECISION.md).
- `graphify-out/GRAPH_REPORT.md`: code graph (navigation aid only).
