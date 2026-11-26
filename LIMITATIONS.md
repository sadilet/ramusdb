# RamusDB: register of limitations, bugs and assumptions

The single place that lists everything that **does not work, only partly works, or
works only thanks to a workaround**. Updated at the end of every phase. When a
limitation is resolved it is not deleted: it gets status `closed` and a pointer to
the fix.

Statuses: `open` · `mitigated` (a workaround exists, the root cause remains) ·
`accepted` (a deliberate trade-off) · `environment` (depends on where the code is
run, not on the code) · `closed`.

Current phase: **5 of 6 done** (Phase 5b: Zig-native HAMT replaced libhamt; Phase 6 not started). The RESP2 network server was added afterwards as an extension, outside the phase numbering (section 7); see the log at the bottom.

---

## 1. Memory

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L1 | closed | **Memory was not reclaimed until `deinit`** (strategy A: arena, no-op `free`). Measured before the fix: ~1.3 KB of garbage per write, 94-99% of allocated memory was garbage, 100,000 keys plus 400,000 writes held 960 MiB. | Was: memory grew without bound under writes; deleting branches returned nothing. | Phase 5b: the index is now a Zig-native reference-counted HAMT on the caller's allocator (`src/engine/trie_index.zig`). Superseded versions are freed at `release`. Measured after (same benchmark): 300,000 overwrites grow memory by 0.00 MiB; 100,000 keys take 4.8 MiB instead of 189 MiB; deleting a diverged branch returns exactly what it owned. `Engine.checkIndex` proves counters and reachability agree. See `docs/MEMORY.md`. |
| L2 | closed | **`hamt_delete` on a version was unsafe** (freed tables shared with other versions). | Was: libhamt could not free memory. | libhamt is no longer used; every table and entry carries a reference count and is freed exactly when the last reference goes. |
| L3 | closed | **Overwriting an existing key allocated an unused key copy.** | Was: ~2% of per-write garbage. | A key and its value now live in one entry, and an overwrite replaces the whole entry; the old one is freed when its last version is released. |
| L4 | closed | **`hamt_pset` duplicated a table and then allocated it again on insert.** | Was: one extra allocation per path level. | Own implementation: one allocation per path level (measured ~590-640 B and ~4 allocations per write). |
| L5 | closed | **Stats were incomplete.** `Stats` counted only libhamt's own allocations; key and value copies and arena capacity were missing. | Was: real memory use was higher than `Stats` showed. | Phase 5: `record_bytes`, `arenaCapacity()` and a census walk. Phase 5b: all of these are replaced; `Stats` now counts every allocation and every free (`liveBytes()`, `liveAllocs()`), exactly, and `checkRefcounts` cross-checks it against the bytes reachable from the roots. |
| L6 | closed | **Out of memory inside libhamt panicked instead of returning an error.** | Was: `Engine.init` and `delete` could not return `OutOfMemory` from those places; no out-of-memory tests. | `set` and `delete` return `error.OutOfMemory`; on failure the input version is unchanged and nothing leaks. Tested at every allocation point with `std.testing.checkAllAllocationFailures` and by forcing failures on a populated index. The order of allocations inside each operation is what makes this safe (documented in `insertAt`). |

## 2. libhamt bugs (upstream, commit `100ec3e`)

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L7 | closed | **Removing a missing key corrupted `size`** (libhamt `rem_recursive`). | Was: wrong `len` and `dbsize`. | Not applicable to the Zig trie: a missing key returns the same version, tested. |
| L8 | closed | **Deep hash collisions lost keys** (libhamt `insert_table` hash-generation mismatch). | Was: data loss with crafted keys. | The Zig trie uses a 64-bit hash and stores fully colliding keys in a linear bucket, so collisions cost time, never correctness. Tested with hash functions that collide on every key and on all but 3 or 12 bits, against a model. The remaining performance risk is L33. |
| L9 | closed | **libhamt's table cache was inconsistent with `hamt_delete`.** | Was: not used. | libhamt is no longer built. |
| L10 | closed | **Missing allocation-failure checks in libhamt.** | Was: see L6. | See L6. |
| L11 | closed | **libhamt's README was out of date** relative to its header. | Was: only the source was authoritative. | libhamt is no longer used. |

## 3. Build and C integration

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L12 | closed | **Signed bit shifts in libhamt** (`1 << 31`, `(1 << 31) - 1`): undefined behavior in C. UBSan in Zig's Debug build aborts. | Was: tests aborted without a workaround. | Fixed by `vendor/hamt/patches/0001-unsigned-bitmask.patch` (seven `1` literals became `1u`). No compiler flags or sanitizer exceptions remain; tests pass in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall. See L28 for the cost of patching. |
| L13 | closed | **libhamt required values to be at least 4-byte aligned and non-NULL** (tagged pointers). | Was: values needed an aligned record. | No such constraint: an entry stores arbitrary bytes, including empty keys and values (tested). Tagged slots are an internal detail, with alignment guaranteed by the allocation. |
| L14 | closed | **libhamt stored keys by pointer**, so every insert copied the key into the arena. | Was: extra allocations. | The key is part of the entry (one allocation with the value). |
| L15 | closed | **`@cImport` is absent from the 0.17.1 langref**, so `addTranslateC` was used. | Was: the libhamt header was translated at build time. | There is no C code in the build any more (`build.zig` has no C step). |
| L16 | environment | **The sandbox blocks `~/.cache/zig`**, so builds used `ZIG_GLOBAL_CACHE_DIR=$PWD/.zig-global-cache`. `zig init` hung in the sandbox. | Only when running inside the sandbox. | Not needed in a normal environment. The cache is in `.gitignore`. |

## 4. Engine and branches

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L17 | accepted | **`get` returns a slice valid only while the caller still holds a reference to the root it read from** (a branch's root is held until the branch is written or deleted; after that the version may be freed at once). | Callers must not keep the slice longer; with real reclamation this is now enforced by memory, not by convention: using a stale slice reads freed memory. | Deliberate. The engine documents the same rule for `Engine.get`. The server respects it: `GET` copies the value into the reply buffer while it holds the engine lock (L40). |
| L18 | mitigated | **The engine is single-threaded.** No synchronization. | Calls must be serialized from outside. | The network server serializes every command behind one mutex (L40); the engine itself is unchanged and still not thread-safe for other embedders. |
| L19 | accepted | **A branch named `main` is created by `init`**, and it can be deleted. An engine with no branches is valid. | In the engine `main` has no special status. The network server does give it one: `DELBRANCH main` is refused (L47), because every connection starts on `main` and `BRANCH` needs a source. | Phase 3 assumption. |
| L20 | open | **Branch names are not validated.** An empty name is allowed. | Odd names are possible. Since the server, any client can now create branches with arbitrary bytes in the name, including the empty name and very long names (error messages echo at most 64 bytes of a name). | One line if it becomes necessary. |
| L21 | accepted | **`Branch.name` and the table key are one allocation**, freed once. | The name cannot be freed separately from the branch. | Internal `Engine` invariant. |
| L22 | open | **No key enumeration** (KEYS, SCAN, iteration), no merge, no diff, no named snapshots. | There is no way to list a branch's keys. Branches can be listed and deleted over the network since the server extension (L43, closed). | Add when needed. Phase 5b makes the interesting ones feasible: the trie is our own code, and two versions can be diffed by skipping tables with equal pointers. |

## 5. Tests and process

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L23 | open | **Every test file must be added by hand to the `test` block in `main.zig`.** A forgotten file silently does not run. | Risk of unnoticed gaps. The three server test files (`resp_test`, `commands_test`, `server_test`) were added the same way; `server_support.zig` is a helper, not a test file. | Alternative: a separate `root.zig` (awaiting owner decision). |
| L24 | mitigated | **Test coverage of failure and adversarial inputs.** Phase 5b added tests for out-of-memory at every allocation point, a failed write on a populated index, and collisions (hash functions that collide on all keys or on all but 3 or 12 bits), including a model-based test over them. | Hash flooding as a performance attack is not tested (see L33). Fixed seeds only (L27). | Remaining gap is the performance of colliding keys. |
| L25 | accepted | **The structural-sharing tests use loose bounds** (at most 16 allocations and 4 KiB per index write; at most 2 KiB per engine write; under 5% of the exact size of full copies). | Would not catch a small degradation. Measured at 10,000 keys: about 4 allocations and about 600 B per write. | Enough for a prototype. |
| L26 | closed | **Structural sharing was verified only behaviorally, not node by node.** libhamt does not expose its tables, so shared and unique nodes could not be counted, and `Stats.hamt_bytes` is cumulative (includes garbage), not live size. | Was: the claim rested on measured write costs and isolation. | Phase 5: `census` walks the tables of any set of roots (`src/engine/hamt_census.c`) and counts distinct and per-root tables exactly. Measured with N = 10,000 and 100 writes per branch: 10 branches occupy 1,070 KiB against 8,124 KiB for 11 full copies (86.8% saved), 100 branches 94.5%. Tested in `memory_test.zig`, and the tests fail if shared tables are miscounted (verified by mutation). See L30. |
| L27 | accepted | **The model-based tests are small-scale.** Engine level: 5 fixed seeds, 8,000 operations each, 200 keys, at most 6 branches. Index level: 2 seeds per configuration, 5,000 operations (1,500 with heavy collisions), 400 keys. Reduced from 20,000 in Phase 5b to keep Debug runs short (L36). | Does not exercise large datasets or long keys. Fixed seeds do not explore new inputs over time. | Add a randomized-seed mode or larger runs if needed. |
| L28 | closed | **The vendored `hamt.c` was no longer identical to upstream** (patch 0001). | Was: updating libhamt meant re-applying the patch. | libhamt is no longer built. `vendor/hamt` and the patch stay in the repository for reference only (see L37). |
| L29 | environment | **IDE setup is machine-specific and ZLS lags the compiler.** Zig is 0.17.1, but the newest Homebrew ZLS is 0.17.0. `.vscode/settings.json` hardcodes `/opt/homebrew/bin/zig` and `/opt/homebrew/bin/zls`. | Rare ZLS false errors or missing completions on 0.17.1-only std/build APIs are possible; `zig build` is authoritative. The config will not work on a machine with a different install prefix. | Same minor version, so ZLS is expected to work. Update ZLS when 0.17.1 is available (`brew upgrade zls`). Adjust the two paths on other machines. |

| L30 | closed | **The census depended on libhamt's private layout** (`#include "hamt.c"`, one C translation unit). | Was: the build compiled `hamt_census.c` instead of `hamt.c`. | The census and the new `checkRefcounts` are pure Zig over our own structures (`trie_index.zig`). The C files are archived in `legacy/libhamt-adapter/`. |
| L31 | closed | **Each live entry cost about 3.2x its payload** (76 B per key). | Was: separate records and allocations for key and value. | A key and its value are one allocation. Measured: 47.6-50.1 B per key (about 2.0x the payload), 1.3 allocations per key at 100,000 keys. |
| L32 | accepted | **Size limits of the trie.** Reference counts are `u32` (a table or entry referenced more than 4 billion times panics with "reference count overflow" instead of corrupting memory) and key and value lengths are stored as `u32` (a key or value of 4 GiB or more is rejected with `error.OutOfMemory`). | Unreachable in practice: 4 billion live references would need tens of GiB of tables alone. | Checked in `retainNode`/`retainEntry`/`newEntry`. |
| L33 | open | **Hash flooding degrades performance, not correctness.** Now reachable by any network client of the server. The default seed is fixed (`Options.seed = 0`), not secret, and Wyhash is not collision resistant against an attacker who knows the seed. Fully colliding keys share one bucket that is scanned and copied linearly. | A client that can choose keys could make operations on those keys O(number of colliding keys). | `Options.seed` exists so the engine can pass a per-process random seed; it is not wired because `Engine.init` has no source of randomness yet. Not tested for speed. |
| L34 | closed | **Writes always copied the path, even when the branch uniquely owned the version.** `Index.set` is non-consuming (must preserve the input snapshot), so it cannot mutate in place. | Was: every exclusive UPDATE allocated ~4 tables (~5 allocs, ~900 B) and released them immediately. | `Engine.set` now tries `Index.tryUpdateInPlace` first: when every node on the root-to-entry path has `refs == 1`, the entry slot is replaced in place (1 alloc / 1 free, entry only). `Index.set` stays purely persistent for snapshot callers. Shared paths and inserts still COW. Measured on main (ReleaseFast, median of 7, same keys/values as rbench small): 100k keys 421.9→69.6 ns/op (~6.1×); 1M keys 678.8→113.6 ns/op (~6.0×); allocs/update 5.05→1; bytes/update 912→92. Server UPDATE: c=1 +25%, c=8 +103%. Covered by `inplace_test.zig`. See L58. |
| L35 | accepted | **Freeing is synchronous and recursive.** Releasing a version that owns a large structure frees all of it in one call, and recursion is as deep as the trie (at most 14 frames). | A pause proportional to what the released version exclusively owns: measured about 380 us to delete a branch that holds 0.9 MiB of its own. Deleting a huge branch could stall the process. | Acceptable for now. If it matters, release could hand work to a queue and free in slices. |
| L36 | accepted | **The Debug test run is slow** (about 60–80 s; ~130 tests including the server's and `inplace_test`; the 15 socket tests add about a second); ReleaseSafe is under a few seconds. `std.testing.allocator` records a stack trace for every allocation and the trie allocates several times per write (the arena avoided this). | Slow feedback in Debug. | Dataset sizes and model-test step counts were reduced (L27). Use `zig build test -Doptimize=ReleaseSafe` for quick runs; run Debug before finishing a phase. |
| L37 | accepted | **Unused code is kept for reference.** `vendor/hamt` (libhamt plus patch 0001) and `legacy/libhamt-adapter/` (the old adapter, census, and the benchmark baseline) are not built or tested. | The archived adapter will not compile against the current `Engine`/`Index` and is not maintained. | Delete both directories when the reference is no longer wanted; nothing depends on them. |

## 6. Deliberately not implemented (per the task)

WAL and disk persistence, replication, clustering, TTL, eviction, Lua, advanced Redis
commands. `EXISTS` and `DEL` take a single key, not a list. (Networking and RESP2 are no
longer on this list: see section 7.)

## 7. Network server (RESP2)

Added as an extension; design and usage are in `docs/SERVER.md`.

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L38 | closed | **Only RESP array requests were accepted: no inline commands, no `ECHO`, no `HELLO`.** | Was: `telnet`/`nc` did not work and `redis-cli --pipe` could not finish its closing inline `ECHO`. | Inline commands (with quotes and escapes, 64 KiB per line), `ECHO` and a RESP2-only `HELLO` were added. `redis-cli --pipe` loaded 50,000 SETs and ended with `errors: 0, replies: 50000`; `redis-cli -3` gets `NOPROTO` and continues in RESP2. RESP3 itself is not supported (L46). |
| L39 | accepted | **Resource limits are fixed and generous, not adaptive.** One task per connection (an OS thread under `Io.Threaded`); at most 1024 connections by default (`--max-connections`); at most 1024 arguments, 64 MiB per bulk string, 64 KiB per inline line and about 64 MiB per request; no idle timeout; no authentication, no TLS; no per-client memory budget. | A client can hold a connection forever, or announce a 64 MiB value and send it slowly, so worst-case input memory is roughly connections x 64 MiB. A client that stops reading its replies keeps its task blocked in a write holding up to about 64 KiB of replies plus one reply. The default bind address is loopback for this reason. | Limits are constants in `resp.Limits` and `Server.Config`. Timeouts, authentication and a global memory cap are future work. |
| L40 | accepted | **All commands are serialized behind one `Io.Mutex`** (exactly one engine caller at a time). The lock is held while a connection runs the commands it has buffered (about one read, at most 64 KiB of replies per round) and never during socket I/O. | No parallelism between clients, so one very large `GET` or a long pipeline delays others by the time to copy it. Reads could safely run in parallel (`get` is read-only), but gain nothing measurable next to a network round trip and would make "concurrent `get`" part of the engine contract. | Deliberate. Switching to `Io.RwLock` is not a one-line change: the lock is taken once per batch of commands in `Server.execute`, so it would have to move to per-command locking (`GET`/`USE` read, `SET`/`DEL`/`BRANCH` write), i.e. into `Connection.process`/`commands.zig`, and it would need the engine to promise that `get` stays read-only. Not worth it without a measured contention problem. **Update:** a contention problem is now measured for write-heavy loads, see L59. |
| L41 | mitigated | **std ties `SO_REUSEADDR` to `SO_REUSEPORT`** (`ListenOptions.reuse_address` sets both). | With the flag on, a second `ramusdb-server` process could bind the same port and the kernel would split clients between two independent engines. With it off (the default), restarting right after the server closed connections itself (for example after `QUIT`) can fail with `AddressInUse` while sockets sit in TIME_WAIT. | Default off; `--reuse-address` / `Config.reuse_address` opt in. Tested: a second server on a used port fails with `AddressInUse`. |
| L42 | open | **No graceful shutdown on SIGINT/SIGTERM.** The process is simply terminated; `Server.run` supports cancelation (and closes all connections cleanly, tested), but `server_main.zig` does not install signal handlers. | Harmless today (memory only, no files to flush); the engine's `deinit` and Debug leak checks do not run on exit. | Wire signals to cancel `run` when persistence arrives. |
| L43 | closed | **No command listed or deleted branches.** | Was: a client could create branches but never remove them. | `BRANCHES` (sorted names) and `DELBRANCH name` were added; deleting a branch frees what only it held (tested: live bytes return exactly to the earlier value). The policy around it is L47. |
| L44 | environment | **The socket tests need loopback networking** and bind port 0. Each test has a 60 s watchdog that panics, so a lost reply fails instead of hanging. | Cannot run in an environment without a loopback interface. Inside Cursor's sandbox the build needs `ZIG_GLOBAL_CACHE_DIR` (L16) and network permission for loopback. | Tests pick free ports and avoid fixed ones. |
| L45 | accepted | **Replies are not byte-identical to Redis in rare cases:** an empty array request (`*0`) is ignored (as Redis does) but a null array (`*-1`) is a protocol error; error texts are RamusDB's; `BRANCH`/`USE`/`BRANCHES`/`DELBRANCH` are new commands; `DEL` takes one key; `HELLO` returns a short RESP2 array. | Clients that depend on exact error wording may differ. | Documented in `docs/SERVER.md`. |
| L46 | accepted | **RESP3 is not supported.** `HELLO 3` is refused with `-NOPROTO`; `HELLO` accepts no `AUTH` or `SETNAME` options. | Clients that require RESP3 cannot connect; clients that fall back to RESP2 (`redis-cli -3`, most libraries) work. | Deliberate: no command needs RESP3 types. |
| L47 | accepted | **Branch deletion policy lives in the server, not the engine, and does not coordinate connections.** `DELBRANCH` refuses `main` and the issuing connection's own selected branch. A connection that had the deleted branch selected is not notified: its next commands get `-ERR branch 'x' does not exist` until it runs `USE`. Any client may delete any other branch, including one another client is using. | There is no ownership or permission model (also no authentication, L39), so clients can destroy each other's branches. Deleting a branch that exclusively holds a lot of data frees it synchronously (L35). | The error is explicit and recoverable (`USE main`); tested across connections. A per-branch owner or protection flag would be needed for anything stricter. |

## 8. Benchmark suite (`bench/`)

Added as an extension; methodology and commands are in `bench/README.md`. It compares
`ramusdb-server` (ReleaseSafe and ReleaseFast) with Redis over RESP on loopback, with one
shared client (`bench/client/rbench.c`). Nothing in `src/`, `build.zig` or `docs/` was changed.

| ID | Status | Limitation | Consequences | What was done / plan |
|---|---|---|---|---|
| L48 | environment | **No CPU pinning on macOS, and the development machine has 2 performance + 4 efficiency cores.** The load generator and the server share all cores; the scheduler decides which core class each runs on. | Throughput at 8-32 clients is bound by core contention, not by either database, and varies from run to run (the efficiency cores are much slower). The 32-client results mostly measure the scheduler. Client CPU is reported so saturation is visible. | Linux `taskset` support exists (`--client-cpus`, `--server-cpus`) but is applied only when requested. For publishable numbers use a Linux machine with separate cores for client and server. |
| L49 | accepted | **The load generator is closed loop** (a client sends its next batch only after the previous one finished) and has no open-loop, fixed-rate mode. | Coordinated omission: when a server stalls, the stalled requests are not "owed" to the statistics, so tail latencies under overload are understated. Latency numbers describe a saturating closed loop, not a service under a fixed arrival rate. | Documented. An open-loop mode with intended send times would fix it; not needed for the throughput comparison asked for. |
| L50 | accepted | **For pipeline depth P > 1 the recorded latency of a command is the round trip of its whole batch** (recorded once per command), not a per-command time. | p50/p99 at P=16..256 mostly reflect batch size and are not comparable with P=1 numbers; they are comparable between the two databases at equal P. | Stated in the output and in `bench/README.md`. |
| L51 | accepted | **`set` and `del` can end before the configured duration** (key budget, memory budget; for `del` the prepopulated keys): unique-key SETs would exhaust RAM and DEL has finite keys. | Windows can be a fraction of a second (100,000 keys deleted at pipelined rates), so their throughput is noisier. Runs that ended early are never presented as full-length ones: `early_terminated`, `termination_reason`, actual duration and budget are in the JSON, CSV and summary, and comparisons between differently-ending runs are labelled not comparable. | `quick`/`standard` use 1,000,000 keys for `del`. Budgets: `--max-set-keys` (default 5,000,000), `--max-set-mb` (default 512 MiB of key+value payload). |
| L52 | accepted | **Server CPU and RSS come from `ps` (macOS) or `/proc` (Linux)** sampled every 2 s, CPU time at the window's start and end; Redis `used_memory` only exists for Redis. Redis on macOS (Homebrew) uses libc `malloc`, not jemalloc. | `ps` CPU time has 10 ms resolution and spawning it perturbs the machine slightly. RSS of the two servers is not a like-for-like "data size": allocator behavior (retention, fragmentation) differs, and macOS and Linux differ again. | Reported as a measurement, not as a verdict. Per-run `rss_baseline`, `rss_after_populate`, `rss_peak`, `rss_end` are kept so the dataset's footprint can be read separately. |
| L53 | accepted | **RamusDB has no `FLUSHALL`, `DBSIZE` or `INFO`**, so a clean state can only be had by restarting the process, and key counts cannot be asked for. | Managed mode starts a fresh server per run (clean, but start-up work is repeated; it is excluded from timing). External mode (`--connect`) cannot reset the server: it isolates each run with a key prefix and `DEL`s its own keys afterwards, which does not reset allocator state, and leftover keys cannot be counted on RamusDB. | Documented. Adding admin commands to the server just for benchmarking was deliberately not done. |
| L54 | accepted | **The benchmark covers GET/SET/DEL only, with uniformly random keys and a single key/value size per run**, one database, no expiry, no large values beyond 1 KiB by default. | Skewed (Zipfian) access, mixed value sizes, big values and the branch commands are not benchmarked; real workloads with hot keys may rank the servers differently. | Out of scope of the request; `rbench` is built to be extended (`bench/README.md`, "Extending"). |
| L55 | environment | **Laptop power and thermal state affects results** (battery vs AC, throttling of a fanless chip, background processes). The environment's power line is recorded in `meta.json`. | Long matrices can drift. Runs alternate the target order each repetition to spread the drift, but absolute numbers are only comparable within one results directory. | Run on AC power, with other applications closed; compare only like with like. |
| L56 | open | **Observation, not investigated further: `ramusdb-server` built with `-Doptimize=ReleaseSafe` uses far more memory and has a heavier tail than the ReleaseFast build on write-heavy workloads.** In the `mini` matrix (`bench/results/mini-demo`, 3 reps) server RSS for `set` / `del` with 100,000 to 1,000,000 keys was about 1.1-1.5 GB under ReleaseSafe versus about 130-280 MB under ReleaseFast (Redis: about 180-690 MB), and p99.9 latency was several times higher. In Zig 0.17.1 `std.process.Init.gpa` (what `server_main.zig` hands to the engine) is `std.heap.SafeAllocator` for `.debug` and `.safe` and `smp_allocator` for `.fast`/`.small` (`std/start.zig`). | The difference is consistent with the allocator choice rather than with RamusDB's data structures, but that was not isolated by an experiment. Anyone benchmarking or deploying the recommended ReleaseSafe build should know that its memory footprint is not representative of the engine. The benchmark reports both builds separately for this reason. | Not changed (the task forbids touching the server). A follow-up could give the server an explicit allocator (for example `smp_allocator` or `c_allocator`) independent of the build mode and re-measure. |
| L57 | open | **Correction/extension of L56: on macOS the ReleaseFast server uses libc `malloc`, not `SmpAllocator`.** `std/start.zig` (0.17.1) picks `c_allocator` whenever libc is linked, and every macOS executable links libSystem; `SmpAllocator` is chosen only without libc (the default for a Linux ReleaseFast build). Verified: `init.gpa.vtable != smp_allocator.vtable` in a ReleaseFast harness and `malloc`/`_xzm_*` frames in `sample` of the running server. Measured on this machine (`bench/profile/results/`): the same existing-key UPDATE costs 413 ns with libc malloc, 304 ns with `smp_allocator` and 293 ns with an unlocked freelist (100,000 keys); 690 / 604 / 582 ns at 1,000,000 keys. | The allocator is about 29% of an UPDATE here and about 42% of the profiled CPU samples (malloc, free, zeroing). Results on macOS and on Linux are therefore not interchangeable, and the engine's own docs/benchmarks (330 ns overwrite) were taken with `smp_allocator` (`src/bench.zig` names it explicitly). The ReleaseSafe memory behavior in L56 is still attributed to `SafeAllocator` and still not isolated. | Not changed (investigation only). A server-side choice of allocator needs no engine change; it should be measured in the server before adopting. |
| L58 | mitigated | **An UPDATE of an existing key on a shared path, and every DEL/insert, still copies the root-to-leaf path** (4-5 tables, ~5 allocs, ~0.9-1.1 KB). Exclusive existing-key UPDATE now replaces the entry in place (L34 closed): 1 alloc, ~92 B, ~70/114 ns at 100k/1M keys. The remaining COW cost is structural for persistence under sharing. | Workloads with many live branches that share structure still pay full COW on updates that hit shared nodes; single-branch UPDATE is ~6× faster than before. DEL and insert are unchanged. | In-place fast path in `Engine.set` / `tryUpdateInPlace`. Profile numbers in `bench/profile/REPORT.md` describe the pre-port COW path. |
| L59 | open | **Measured contention in the server: every connection thread spends about 62% of its time parked in a futex on the global command mutex at 8 clients, and the SET work done under the lock runs about 2.4 times slower than the same SET in a single thread.** `Io.Mutex` (0.17.1) never spins: a contended `lock` goes straight to `futexWait` and `unlock` issues a wake. `sample` of `ramusdb-server` under `rbench --workload update` (8 clients, pipeline 16): 29,403 of 53,246 samples in `__ulock_wait2`, about 1.0 core of useful work across 8 threads, 114% server CPU, 757,000 ops/s; Redis reached 1,228,000 ops/s in the same setting. The estimate of 0.97 us of index work per SET under the lock (versus 0.41 us at one client and 0.41 us in the isolated harness) combines the sampled share with `ps` CPU time and is approximate. A controlled test with a FIFO ticket lock (no futex) shows the same UPDATE costing 410 / 479 ns with 1 / 2 threads in turn (pipeline 16) and 433 / 696 ns at batch 1, i.e. part of the slowdown is cache migration of the shared index between cores; the 4- and 8-thread rows of that test are invalid on this 2P+4E machine (lock-holder preemption, L48). | Write throughput does not scale with clients, and p99 grows (729 us versus 211 us for Redis at 8 clients). Parsing and reply formatting also run under the lock (`Server.execute`). This is the measured contention problem that L40 said was missing; L40's reasoning that reads gain nothing no longer holds for this write-only load, but the same sampling was not repeated for GET. | Not changed. L40 is updated (now measured). |
| L60 | accepted | **At 1 client and pipeline 16 both servers are about 60% CPU-busy, so the "parity" on UPDATE there is bound by syscalls and the load generator, not by the index.** `ps` CPU during the sampled window: RamusDB 62%, Redis 60% (739,000 versus 707,000 ops/s); at 8 clients Redis was 92% busy on its main thread. In RamusDB's profile the index (insertAt, releaseNode, malloc, free) is about 49% of the server's compute samples, which at 0.84 us CPU per op matches the isolated 0.41 us per UPDATE. | Parity at 1 client does not show that the index update is as cheap as Redis's (0.14 us versus 0.41 us); it shows the round trip dominates. The benchmark summary should not be read as an engine comparison for writes at low concurrency. | Documented in `bench/profile/REPORT.md`; the benchmark suite itself is unchanged. |

---

## Log by phase

### Phase 1: inspection
Found: L1, L2, L7, L8, L9, L10, L11, L13, L14, L15. Owner decisions: continue with
libhamt, memory strategy A.

### Phase 2: project and adapter
Added: L3, L4, L5, L6, L12, L16, L23. Mitigated: L2, L7, L9, L12. Awaiting owner
confirmation: the flags in L12 (resolved after Phase 4, see the entry at the bottom),
the test layout in L23.

### Phase 3: engine and branches
Added: L17, L18, L19, L20, L21, L22, L24, L25. Implemented the root ownership
protocol (`retain` and `release`), so far as bookkeeping only, without freeing (L1).

### Phase 4: branching and isolation tests
Added: L26, L27. Changed: L24 (partly narrowed), L25 (wider scope). No new product
bugs found: isolation, deletion order and the model-based test all pass. A flaw in
my own first draft of the sharing tests was found and fixed: they compared write cost
to cumulative allocation (which includes garbage) instead of to a lower bound on the
live dataset size (L26). Test sensitivity was verified by mutation: replacing the
persistent `set` or `delete` with libhamt's in-place `hamt_set` or `hamt_remove`
makes 8 and 6 tests fail respectively, including the model-based test.

### Between Phase 4 and Phase 5: vendored patch
Closed: L12 (owner chose the patch over compiler flags). Added: L28. The seven signed
`1` literals in `hamt.c` became `1u`; `-fwrapv -fno-sanitize=shift` were removed from
`build.zig`. All 34 tests pass in Debug (full C UBSan), ReleaseSafe, ReleaseFast and
ReleaseSmall, and the patch was verified to apply to a pristine copy of upstream.

### IDE setup
Added: L29. Installed ZLS 0.17.0 (Homebrew), the `ziglang.vscode-zig` and
`vadimcn.vscode-lldb` extensions, and `.vscode/` (settings, tasks, launch,
extension recommendations). `zig build test`: 34/34 pass.

### Phase 5: memory and sharing review (review only, no reclamation code)
Closed: L5, L26. Changed: L1 (measured: 94-99% of allocated memory is garbage, ~1.3 KB
per write, and deleting branches is not the main source), L3 (decided not to fix), L17
(note on a copying collector), L24 (not addressed). Added: L30, L31. Note: L29 was added
outside this work (IDE setup), so the new entries start at L30. New: the census walk
(`hamt_census.c`), `Stats.record_bytes`, `arenaCapacity()`, `Engine.census()`, the
`zig build memreport` tool and `docs/MEMORY.md` (ownership audit, measurements, options,
recommendation). Census tests were checked by mutation. Decision pending with the owner:
whether and how to reclaim memory (recommended: a copying collection), see `docs/MEMORY.md`.

### Phase 5b: Zig-native reference-counted HAMT (option F) replaces libhamt
Closed: L1, L2, L3, L4, L6, L7, L8, L9, L10, L11, L13, L14, L15, L28, L30, L31 (L5, L12
and L26 were already closed). Changed: L17 (now enforced by memory), L22 (diff and
enumeration became feasible), L24 (now mitigated), L25 and L27 (new numbers; test sizes
reduced). Added: L32 (size limits), L33 (flooding is a performance risk only), L34
(writes always copy the path), L35 (synchronous frees), L36 (slow Debug tests), L37
(archived code). New: `src/engine/trie_index.zig` (persistent HAMT with reference
counts, 64-bit hash, collision buckets, canonical shape, exact `Stats`, `census`,
`checkRefcounts`), `Engine.checkIndex`, `src/bench.zig` (`zig build bench`). The C
code left the build; `delete` now returns `!Root`. 53 tests pass in Debug and
ReleaseSafe. Measured against the arena version (ReleaseFast, 100,000 keys): memory
189 MiB -> 4.8 MiB, 400,000 writes no longer grow memory (+770 MiB before), get
about 98 -> 30 ns, insert 452 -> about 320 ns, overwrite 466 -> about 330 ns, first writes
on a new branch 446 -> about 300 ns, deleting a branch now takes about 380 us (before: free was a no-op).

### Extension: RESP2 network server
Added: L38, L39, L40, L41, L42, L43, L44, L45. Changed: L17 (note: the server copies
under the lock), L18 (now mitigated by the server's mutex), L20 (reachable from the
network), L22 (no branch listing or deletion over the wire), L23 (three test files added
by hand), L33 (reachable by network clients), L36 (Debug run about 60 s, 116 tests).
Section 6: networking and RESP removed from "not implemented". New: `src/server/`
(`resp`, `session`, `commands`, `connection`, `server`), `src/server_main.zig`
(`ramusdb-server`, `zig build server`), `docs/SERVER.md`, tests `resp_test`,
`commands_test`, `server_test` (63 tests; 116 in total, passing in Debug, ReleaseSafe,
ReleaseFast and ReleaseSmall; the ReleaseSafe suite was run 20 times with no failure).
The engine was not modified. Verified with a real `redis-cli` 8.12.0 (SET/GET/BRANCH/USE
session, quoted values, a 5 MB binary value, 20,000 pipelined SETs). Test sensitivity was
checked by mutation (BRANCH ignoring the selected branch: 2 tests fail; parser ignoring a
missing CRLF: 3 tests fail). Two Zig 0.17.1 findings: the array repetition operator `**`
no longer exists (use `@splat` or build at run time), and `std.testing.FailingAllocator`
keeps failing after its first induced failure. A double `close` of a socket aborts in
Debug builds only (found in a test of mine, fixed).

### Extension: inline commands, ECHO/HELLO, BRANCHES/DELBRANCH
Closed: L38, L43. Added: L46 (no RESP3), L47 (branch deletion policy). Changed: L19 (the
server protects `main`), L39 (64 KiB inline line), L45 (new commands). New: inline parser in
`src/server/resp.zig` (`Request`, a port of Redis's quoting rules), `ECHO`, `HELLO`,
`BRANCHES`, `DELBRANCH` in `src/server/commands.zig`, the "Production build" section of
`docs/SERVER.md`. 29 tests added (145 in total). The engine was not modified (`BRANCHES`
reads the public `branches` table; `DELBRANCH` uses the existing `deleteBranch`). Verified
with real tools: `redis-cli --pipe` (50,000 SETs, 0 errors), `redis-cli -3`, a piped
`redis-cli` session, `nc` with inline commands, and `redis-benchmark` against ReleaseSafe and
ReleaseFast builds. Two mistakes of mine in tests, both a misreading of the quoting rule
(a closing quote must be followed by whitespace or the end of the line, as in Redis), not
parser bugs.

### Extension: benchmark suite (`bench/`)
Added: L48, L49, L50, L51, L52, L53, L54, L55, L56. Changed: none. New: `bench/` (load
generator `client/rbench.c`, orchestrator `ramusbench.py`, `report.py`, `conf/redis.conf`,
profiles `smoke`/`mini`/`quick`/`standard`/`full`, tests, `README.md`); `.gitignore` now
ignores `bench/build/`, `bench/results/` and `__pycache__/`. The engine, the server,
`build.zig` and `docs/` were not modified; RamusDB is built with the existing
`zig build -Doptimize=... -p bench/build/<target>`. Verified: 17 load-generator tests
against a fake server that injects errors, wrong values, missing keys, wrong `DEL` results,
dropped connections and hangs (all detected and counted), budget/early-termination tests, a
256 x 4 KiB pipeline test (no deadlock); a test that `rbench`'s command counts equal
Redis's own `total_commands_processed` exactly (mixed, update, get); identical dataset
digests on Redis and RamusDB for equal seeds; a smoke run (21 runs) and a `mini` matrix (135
runs, 3 repetitions, 0 invalid). One real defect of my own was found and fixed by the tests:
a batch that failed after the measured window closed marked the run invalid but its failed
operations were not counted. `rbench` reads about 125-155% of `redis-benchmark` at equal
settings (that tool is single-threaded and heavier per request), so the client is not what
limits Redis here.

### Investigation: UPDATE cost versus Redis (`bench/profile/`)
Added: L57, L58, L59, L60. Changed: L40 (contention now measured, see L59), L56 (the
allocator it names is wrong for macOS builds: see L57; the SafeAllocator explanation for
ReleaseSafe is untouched). Investigation only: `src/`, `build.zig` and `docs/` were not
modified. New: `bench/profile/` (`make_instrumented.py` generates a counter-instrumented copy of
`trie_index.zig` into git-ignored `bench/build/profile/` and fails if an anchor no longer
matches; `update_profile.zig` + `run.sh` build and run the counts, timings, allocator and
lower-bound ablations and a multi-thread ticket-lock test against the unmodified Engine;
`server_sample.py` samples a live server under `rbench`; `results/`; `REPORT.md`). The
instrumented copy allocates exactly like production (allocs, bytes, frees and live bytes equal
over 1.5 M and 6.9 M operations). Instrumented code is never used for timing.

### Port: ownership-aware in-place UPDATE
Closed: L34. Changed: L58 (now mitigated — exclusive UPDATE is in-place; shared/insert/DEL
still COW). New: `Index.tryUpdateInPlace` in `src/engine/trie_index.zig`, `Engine.set` fast
path, docs in `index.zig` / engine ownership protocol, `src/tests/inplace_test.zig` (exclusive
and shared updates, BRANCH/drop exclusivity, snapshot preservation, OOM, shutdown with multiple
roots, randomized multi-branch model). `Index.set` remains snapshot-preserving. Measured on
the main tree (ReleaseFast, Apple A18 Pro, Zig 0.17.1; index median of 7; server one run each
with rbench warm-up 4 s / measure 14 s, 100k keys, P=16): index 100k 421.9→69.6 ns/op,
1M 678.8→113.6 ns/op; allocs/update 5.05→1, bytes 912→92; server UPDATE c=1 800k→1000k ops/s
(+25%), c=8 751k→1.52M ops/s (+103%). Full suite passes Debug and ReleaseSafe.
