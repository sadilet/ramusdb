# Graph Report - ramusDB  (2026-11-29)

## Corpus Check
- cluster-only mode — file stats not available

## Summary
- 1253 nodes · 2544 edges · 65 communities (51 shown, 14 thin omitted)
- Extraction: 98% EXTRACTED · 2% INFERRED · 0% AMBIGUOUS · INFERRED: 45 edges (avg confidence: 0.85)
- Token cost: 0 input · 0 output

## Graph Freshness
- Built from commit: `60fe821b`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- rbench.c
- ramusbench.py
- ownership_test.zig
- hamt.c
- branch_profile.zig
- cow_profile.zig
- set_profile.zig
- update_profile.zig
- inplace_insert_test.zig
- inplace_del_test.zig
- summarize_branch.py
- hamt_adapter.zig
- suffix_set_test.zig
- RbenchCorrectness
- trie_index.zig
- .slots
- sys
- report.py
- statistics
- re
- engine.zig
- commands.zig
- inplace_test.zig
- server_bench.py
- del_profile.zig
- verify_digest_test.zig
- branch_isolation_test.zig
- index_test.zig
- server_sample.py
- Census
- resp.zig
- test_redis_counts.py
- std
- connection.zig
- bench.zig
- server.zig
- server_test.zig
- physicalNode
- summarize_index.py
- server_main.zig
- build.zig
- StructureError
- memreport.zig
- Client
- resp_test.zig
- TestServer
- index_bench.sh
- Svg
- Removal
- SetInPlaceResult
- SetTerminal
- DeleteInPlaceResult
- SetMode
- Line
- Result
- InPlaceResult
- Action
- Request
- branch_bench.sh
- cow_bench.sh
- run_abba.sh
- run_final.sh
- rot3.sh
- rot4.sh

## God Nodes (most connected - your core abstractions)
1. `RbenchCorrectness` - 23 edges
2. `Fuzzer` - 23 edges
3. `main()` - 22 edges
4. `runBranches()` - 17 edges
5. `run_rbench()` - 14 edges
6. `rem_recursive()` - 14 edges
7. `runScenario()` - 14 edges
8. `main()` - 14 edges
9. `runTiming()` - 14 edges
10. `Server` - 13 edges

## Surprising Connections (you probably didn't know these)
- `census_walk()` --calls--> `get_popcount()`  [INFERRED]
  legacy/libhamt-adapter/hamt_census.c → vendor/hamt/src/hamt.c
- `side()` --calls--> `med()`  [INFERRED]
  bench/profile/compare_branch_ab.py → bench/profile/summarize_branch.py
- `side()` --calls--> `med()`  [INFERRED]
  bench/profile/compare_branch_ab.py → bench/profile/summarize_branch.py
- `cmd_report()` --calls--> `build_report()`  [EXTRACTED]
  bench/ramusbench.py → bench/report.py
- `execute()` --calls--> `build_report()`  [EXTRACTED]
  bench/ramusbench.py → bench/report.py

## Import Cycles
- None detected.

## Communities (65 total, 14 thin omitted)

### Community 0 - "rbench.c"
Cohesion: 0.06
Nodes (52): account(), account_failures_only(), append_cmd(), build_batch(), conn_close(), conn_headers(), conn_open(), count_ok() (+44 more)

### Community 1 - "ramusbench.py"
Cohesion: 0.06
Nodes (39): add_common(), cmd_build(), cmd_crosscheck(), cmd_info(), cmd_matrix(), cmd_report(), cmd_run(), cmd_serve() (+31 more)

### Community 2 - "ownership_test.zig"
Cohesion: 0.06
Nodes (33): Counters, Frozen, Fuzzer, HashConfig, initEngine(), Op, bad, branch (+25 more)

### Community 3 - "hamt.c"
Cohesion: 0.07
Nodes (32): census_walk(), ramus_hamt_walk(), delete_recursive(), get_popcount(), get_pos(), hamt_copy_shallow(), hamt_delete(), hamt_get() (+24 more)

### Community 4 - "branch_profile.zig"
Cohesion: 0.08
Nodes (45): Arm, base, drop, fork, forkmain, buildStream(), clockCost(), Counting (+37 more)

### Community 5 - "cow_profile.zig"
Cohesion: 0.08
Nodes (40): Acc, buildStream(), clockPairNs(), Dist, uniform, zipf, emitPathShape(), fillKeys() (+32 more)

### Community 6 - "set_profile.zig"
Cohesion: 0.09
Nodes (26): Acc, Counting, CountResult, delOp(), Fast, Free, loopMain(), main() (+18 more)

### Community 7 - "update_profile.zig"
Cohesion: 0.08
Nodes (24): Acc, Bench, Counting, CountResult, delOp(), Fast, Free, main() (+16 more)

### Community 8 - "inplace_insert_test.zig"
Cohesion: 0.08
Nodes (19): Case, Delta, expectSameShape(), Fixture, Harness, initEngine(), keyFor(), Mix (+11 more)

### Community 9 - "inplace_del_test.zig"
Cohesion: 0.09
Nodes (18): Case, Delta, expectSameShape(), Fixture, Harness, hexEngine(), initEngine(), keyFor() (+10 more)

### Community 10 - "summarize_branch.py"
Cohesion: 0.15
Nodes (27): discard_table(), side(), load(), main(), mem_table(), whole_run(), window_table(), side() (+19 more)

### Community 11 - "hamt_adapter.zig"
Cohesion: 0.08
Nodes (16): allocate(), asHamt(), Census, cMalloc(), cRealloc(), deinit(), delete(), fromCtx() (+8 more)

### Community 12 - "suffix_set_test.zig"
Cohesion: 0.10
Nodes (21): bucketTwin(), Case, bucket_append_below_shared, bucket_update_below_shared, free_slot_below_shared, shared_root, split_below_shared, update_below_shared (+13 more)

### Community 13 - "RbenchCorrectness"
Cohesion: 0.12
Nodes (3): FakeServer, RbenchCorrectness, run_rbench()

### Community 14 - "trie_index.zig"
Cohesion: 0.08
Nodes (13): allocNode(), create(), createWithOptions(), freeEntry(), freeNode(), Node, Options, PathStep (+5 more)

### Community 15 - ".slots"
Cohesion: 0.24
Nodes (19): checkNode(), copyRetain(), fragment(), get(), insertAt(), insertBucket(), makePair(), releaseNode() (+11 more)

### Community 16 - "sys"
Cohesion: 0.14
Nodes (16): apply(), main(), main(), main(), main(), build(), check(), collect() (+8 more)

### Community 17 - "report.py"
Cohesion: 0.13
Nodes (19): aggregate(), build_report(), compare(), config_key_of(), cv_pct(), f_lat(), f_num(), f_ops() (+11 more)

### Community 18 - "statistics"
Cohesion: 0.13
Nodes (12): fit(), solve(), build(), check(), collect(), figures(), load(), main() (+4 more)

### Community 19 - "re"
Cohesion: 0.12
Nodes (10): main(), run(), main(), runs(), cmd_alloc_free(), cmd_lines(), cmd_split(), cmd_threads() (+2 more)

### Community 21 - "commands.zig"
Cohesion: 0.21
Nodes (12): cmdBranch(), cmdBranches(), cmdDel(), cmdDelBranch(), cmdGet(), cmdSet(), cmdUse(), Command (+4 more)

### Community 22 - "inplace_test.zig"
Cohesion: 0.24
Nodes (8): deadBranches(), keyFor(), liveBranches(), Model, rootOf(), runModel(), sameVersion(), valueFor()

### Community 23 - "server_bench.py"
Cohesion: 0.25
Nodes (10): cmd_build(), cmd_run(), cmd_summary(), main(), one(), rbench(), spread(), start() (+2 more)

### Community 24 - "del_profile.zig"
Cohesion: 0.23
Nodes (13): IpSnap, ipText(), keySlice(), main(), makeKey(), median(), nsBetween(), printLine() (+5 more)

### Community 26 - "branch_isolation_test.zig"
Cohesion: 0.28
Nodes (14): activeCount(), expectFilled(), expectValue(), fill(), keyFor(), Model, randomActiveSlot(), rootOf() (+6 more)

### Community 27 - "index_test.zig"
Cohesion: 0.26
Nodes (11): Config, expectCanonical(), expectValue(), failedWriteScenario(), failureScenario(), keyFor(), modelValue(), put() (+3 more)

### Community 28 - "server_sample.py"
Cohesion: 0.42
Nodes (11): cpu_seconds(), do_sample(), kind_del(), cmd(), kind_set(), kind_update(), main(), rb() (+3 more)

### Community 29 - "Census"
Cohesion: 0.15
Nodes (6): Census, CensusWalker, Checker, checkRefcounts(), deinit(), Stats

### Community 30 - "resp.zig"
Cohesion: 0.21
Nodes (9): Limits, parse(), parseCount(), parseInline(), readLine(), splitInline(), writeError(), writeLine() (+1 more)

### Community 31 - "test_redis_counts.py"
Cohesion: 0.22
Nodes (3): free_port(), info_commands(), RedisCounts

### Community 33 - "connection.zig"
Cohesion: 0.17
Nodes (6): process(), replyProtocolError(), Status, close, need_input, output_full

### Community 34 - "bench.zig"
Cohesion: 0.24
Nodes (6): Counting, keyFor(), kib(), main(), mib(), nsPerOp()

### Community 35 - "server.zig"
Cohesion: 0.22
Nodes (5): Config, rejectConnection(), run(), sendAll(), serveConnection()

### Community 36 - "server_test.zig"
Cohesion: 0.31
Nodes (3): clientTask(), runClient(), TestClient

### Community 37 - "physicalNode"
Cohesion: 0.33
Nodes (7): digestU64(), Entry, entryContentDigest(), physicalDigest(), physicalNode(), shapeDigest(), shapeNode()

### Community 38 - "summarize_index.py"
Cohesion: 0.39
Nodes (5): cell(), fmt_alloc(), load(), main(), parse()

### Community 39 - "server_main.zig"
Cohesion: 0.32
Nodes (7): CliError, InvalidValue, MissingValue, UnknownOption, describe(), main(), parseArgs()

### Community 40 - "build.zig"
Cohesion: 0.33
Nodes (6): build(), createModule(), VerifyTier, quick, regular, stress

### Community 41 - "StructureError"
Cohesion: 0.29
Nodes (7): StructureError, BadBucket, BadTable, DeadNodeReachable, LenMismatch, MisplacedEntry, UncollapsedTable

### Community 42 - "memreport.zig"
Cohesion: 0.52
Nodes (6): crossCheck(), fill(), kib(), main(), mib(), ratio()

### Community 44 - "resp_test.zig"
Cohesion: 0.43
Nodes (4): expectArgs(), expectInline(), expectInvalid(), parseOne()

### Community 46 - "index_bench.sh"
Cohesion: 0.60
Nodes (5): build(), exe(), harness_args(), index_bench.sh script, usage()

### Community 48 - "Removal"
Cohesion: 0.40
Nodes (5): Removal, empty, entry, node, not_found

### Community 49 - "SetInPlaceResult"
Cohesion: 0.40
Nodes (5): SetInPlaceResult, exists, ineligible, inserted, updated

### Community 50 - "SetTerminal"
Cohesion: 0.40
Nodes (5): SetTerminal, bucket_append, found, free_slot, split

### Community 52 - "DeleteInPlaceResult"
Cohesion: 0.50
Nodes (4): DeleteInPlaceResult, absent, ineligible, removed

### Community 53 - "SetMode"
Cohesion: 0.50
Nodes (4): SetMode, insert_only, upsert, write

### Community 54 - "Line"
Cohesion: 0.50
Nodes (4): Line, incomplete, invalid, line

### Community 55 - "Result"
Cohesion: 0.50
Nodes (4): Result, complete, incomplete, invalid

### Community 56 - "InPlaceResult"
Cohesion: 0.67
Nodes (3): InPlaceResult, done, ineligible

### Community 57 - "Action"
Cohesion: 0.67
Nodes (3): Action, close, keep_open

## Knowledge Gaps
- **90 isolated node(s):** `bucket_append_below_shared`, `bucket_update_below_shared`, `free_slot_below_shared`, `shared_root`, `split_below_shared` (+85 more)
  These have ≤1 connection - possible missing edges. (Counts symbols only; 399 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **14 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **What connects `bucket_append_below_shared`, `bucket_update_below_shared`, `free_slot_below_shared` to the rest of the system?**
  _90 weakly-connected nodes found - possible missing edges._
- **Should `rbench.c` be split into smaller, more focused modules?**
  _Cohesion score 0.05570745044429255 - nodes in this community are weakly interconnected._
- **Should `ramusbench.py` be split into smaller, more focused modules?**
  _Cohesion score 0.05593607305936073 - nodes in this community are weakly interconnected._
- **Should `ownership_test.zig` be split into smaller, more focused modules?**
  _Cohesion score 0.06237424547283702 - nodes in this community are weakly interconnected._
- **Should `hamt.c` be split into smaller, more focused modules?**
  _Cohesion score 0.0711864406779661 - nodes in this community are weakly interconnected._
- **Should `branch_profile.zig` be split into smaller, more focused modules?**
  _Cohesion score 0.08357685563997662 - nodes in this community are weakly interconnected._
- **Should `cow_profile.zig` be split into smaller, more focused modules?**
  _Cohesion score 0.07767722473604827 - nodes in this community are weakly interconnected._