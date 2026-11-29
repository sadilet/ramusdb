# RamusDB: session handoff

Snapshot for a fresh session. Last updated 2026-11-29 at commit `b414dce`.
Read `CLAUDE.md` first, then this file, then verify against the repository.

## Project

Experimental in-memory key-value database in Zig (0.17.1) built around cheap,
independently writable branches. Each branch is a root of a persistent,
reference-counted HAMT; `BRANCH` retains the source root and copies nothing.
A RESP2 server (`zig build server`, port 6380) speaks to `redis-cli`.
Overview: [README.md](README.md).

## Current state

- Phases 1-5b done; Phase 6 sub-phases 6.1, 6.2, 6.3, 6.3b, 6.4, 6.4b done.
  The latest completed phase is **6.4b** (shared-suffix DEL in `Engine.del`).
- Working tree clean on `main` at the time of writing.
- Recorded gates for 6.4b (from the `LIMITATIONS.md` log, not re-run when this
  file was written): `zig build test` 284/284 in Debug and ReleaseSafe,
  `zig build test-ownership` 12/12 in the quick, regular and stress tiers,
  `zig fmt --check src` clean, mutation survey 15/15.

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
| `b414dce` | Graphify skill and `graphify-out/` |
| `bd716fb` | Phase 6.4b benchmarks and results |
| `0df0863` | Phase 6.4b: shared-suffix DEL in `Engine.del` (base for A/B: `60fe821`) |
| `cbc8c4a` | Phase 6.3b benchmarks and results |
| `99c8f16` | Phase 6.3b: shared-suffix SET in `Engine.set` |
| `9fc5ac7` | Phase 6.1: ownership verification, randomized branch isolation |
| `391a89e` | Table allocation alignment fix (L72) |

Measured effect (Apple A18 Pro, 1M keys, details in the reports):
SET on a fork 1.76x faster over the first 1M writes (289 -> 164 ns,
336 -> 104 B); DEL on a fork 1.6x-2.6x faster during the first 300k writes,
64-87% fewer bytes.

## Settled decisions

- libhamt replaced by the Zig-native HAMT (Phase 5b, option F).
- In-place UPDATE / DEL / INSERT for exclusively owned paths: adopted.
- Shared-suffix SET (6.3b) and DEL (6.4b): adopted, with L87 and L92 open.
- Write prefetch and an alternative allocator: no effect, not pursued (6.3).
  Smaller fan-out: only modeled, not recommended.
- Server is RESP2 only; no persistence, auth or RESP3 (L45, L46, L53).

## Open issues

Verified as open in [LIMITATIONS.md](LIMITATIONS.md) (statuses there are
authoritative):

- **L87**: possible residual cost up to ~10% on exclusive UPDATE at 1M keys
  after 6.3b; code-generation sensitivity of the hot path. Unresolved.
- **L92**: possible cost up to ~8% on exclusive DEL hits after 6.4b.
  Unresolved; IQRs overlap in every cell.
- **L79**: after a fork, uniform writes stay on the COW path for a long time
  (improved by 6.3b/6.4b; L84 describes the remaining inherent cost).
- **L59**: server contention on the global command mutex (~62% parked at 8
  clients).
- Others open: L20 (branch names unvalidated), L22 (no key enumeration, merge,
  diff), L23 (manual test registration), L33 (hash flooding, fixed seed), L42
  (no graceful shutdown), L77 (mutation survey is manual).

Hypotheses, not verified: the reports suggest a Linux run with pinned cores and
performance counters could settle L87 and L92 (laptop timing modes,
`DEL_COW_REPORT.md` 10.7). `COW_REPORT.md` names the first-writes privatization
cost (L84) as a further candidate.

## Next agreed task

None recorded in the repository. The candidates above are suggestions from the
reports, not agreed tasks.

## References

- [README.md](README.md): overview, benchmark snapshot, COW write cost.
- [LIMITATIONS.md](LIMITATIONS.md): register (L1-L92) and per-phase log.
- [docs/MEMORY.md](docs/MEMORY.md): memory ownership and invariants.
- [docs/SERVER.md](docs/SERVER.md): commands, RESP support, server design.
- [docs/TESTING.md](docs/TESTING.md): test tiers, replay, mutation survey.
- [bench/README.md](bench/README.md), [bench/profile/README.md](bench/profile/README.md):
  benchmark suites and methodology.
- Reports in `bench/profile/reports/`: `UPDATE_REPORT.md`, `DEL_REPORT.md`,
  `SET_REPORT.md`, `BRANCH_REPORT.md` (6.2), `COW_REPORT.md` (6.3, 6.3b in
  section 10), `DEL_COW_REPORT.md` (6.4, 6.4b in section 10).
- `graphify-out/GRAPH_REPORT.md`: code graph (navigation aid only).
