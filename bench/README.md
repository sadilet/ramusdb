# RamusDB vs Redis benchmark suite

A reproducible benchmark of **RamusDB and Redis as stand-alone in-memory key-value
servers**, both reached over **RESP on localhost TCP** by the **same client program**.
It never links against RamusDB, never touches `src/`, and uses only the server binary, its
`--addr/--port` flags and the wire protocol.

```
bench/
  client/rbench.c       the load generator: one C file, libc + pthreads only
  ramusbench.py         orchestrator + CLI: Python 3 standard library only
  report.py             aggregation, CSV/JSON, terminal summary, SVG charts
  conf/redis.conf       the Redis configuration used (persistence off)
  profiles/*.json       smoke | mini | quick | standard | full matrices
  tests/                correctness tests of the load generator itself
  profile/              SET / UPDATE / DEL before-after runs, harnesses, raw results (see profile/README.md)
  build/                (generated) rbench + RamusDB binaries      -- git-ignored
  results/              (generated) one directory per benchmark run -- git-ignored
```

**Why C + Python.** Load generation has to be faster than the servers or it measures
itself. A Python client is limited by the GIL (tens of thousands of ops/s per process); C
with one thread and one socket per client reaches millions of ops/s with pipelining and
measures time with `clock_gettime`. Python is used for everything where speed is
irrelevant: launching servers, the matrix, repetitions, metadata, reports. Neither needs a
package manager; a C compiler (`cc`, `clang`, `gcc`) and Python 3.8+ are enough. Go was
not installed and a Zig client would depend on the very new `std.Io` API.

## Results: in-place SET and DEL

Operations per second (higher is better), 1,000,000-key tree. "Before" is RamusDB without the
in-place path for that operation (SET: before in-place insert; DEL: before in-place delete),
"after" is the current tree. Each row ran in one session, with Redis alongside.

| Workload | Clients | RamusDB before | RamusDB after | Redis |
|---|---:|---:|---:|---:|
| SET, new keys | 1 | 617k | 981k | 709k |
| SET, new keys | 8 | 627k | 1,118k | 1,260k |
| DEL | 1 | 667k | 911k | 766k |
| DEL | 8 | 671k | 1,018k | 1,402k |

With one client RamusDB is now ahead of Redis on both; with eight it is behind (SET 0.89x, DEL 0.73x).
UPDATE of existing keys was made in-place earlier. It is not in the table: it was measured before
and after only once, on a 100,000-key set without Redis (800k to 1,000k with 1 client, 751k to 1,522k
with 8), and in the 1,000,000-key runs its 5 repetitions spread by 7-25%, too much to rank it against Redis.

**Workload.** `rbench` (C, [`client/rbench.c`](client/rbench.c)) over loopback TCP, pipeline depth 16, 16-byte keys,
64-byte values, a fresh server process for every run. SET: load 1,000,000 keys, then insert 1,000,000 new
keys (every SET adds a key). DEL: load 1,000,000 keys, delete each once. Both windows end when the keys are
used up and last 0.7-1.6 s. Each figure is the median of 5 runs; the order of the servers rotates between
runs. The fastest and slowest of the 5 runs are 2-9% apart (Redis DEL with 8 clients: 20%).

**Environment.** Apple A18 Pro (2 performance + 4 efficiency cores), 8 GB, macOS 26.6, Zig 0.17.1 `ReleaseFast`;
Redis 8.12.0 with persistence off and one I/O thread ([`conf/redis.conf`](conf/redis.conf)). Client and servers
share the machine.

**Caveat.** These are local benchmarks on one small machine. Absolute numbers depend on the hardware and the workload
(key and value sizes, tree size, number of clients), and a re-run on the same machine moves them by several percent.
The in-place paths apply when a branch exclusively owns the tables it changes; a mutation on tables shared with
another branch still copies the path ([`LIMITATIONS.md`](../LIMITATIONS.md), L66).

Raw per-run JSON: [`profile/results/set/inplace-ab/server/`](profile/results/set/inplace-ab/server/) (SET) and
[`profile/results/del/inplace-ab/`](profile/results/del/inplace-ab/) (DEL). To repeat them, and for the before/after
setup, the index-level harnesses and the profiling tools, see [`profile/README.md`](profile/README.md):

```sh
python3 bench/ramusbench.py build                                      # rbench, once
bench/profile/server_bench.py run grow-1m --reps 5                     # SET, current ramus-fast build and Redis
bench/profile/server_bench.py run del-1m --reps 5                      # DEL
```

## Quick start

Requirements: `zig` (to build RamusDB), a C compiler, Python 3, and `redis-server` on `PATH`
(`brew install redis`). Run everything from the repository root.

```sh
# 0. build the load generator and both RamusDB builds (ReleaseSafe and ReleaseFast)
python3 bench/ramusbench.py build

# 1. start RamusDB by hand (optional: the runner starts servers itself)
python3 bench/ramusbench.py serve ramus-fast        # or ramus-safe; prints the port

# 2. start Redis with the benchmark configuration (persistence off, config is verified)
python3 bench/ramusbench.py serve redis

# 3. run individual workloads (comma lists expand to a cross product)
python3 bench/ramusbench.py run --workload get --clients 8 --pipeline 16 --targets ramus-fast,redis
python3 bench/ramusbench.py run --workload set,update --clients 1,8,32 --pipeline 1,64 \
        --value-size small,medium,large --keys 100000 --duration 30 --warmup 10 --reps 3

# 4. run a whole matrix
python3 bench/ramusbench.py matrix --profile smoke       # ~3 min: does everything work?
python3 bench/ramusbench.py matrix --profile mini        # ~20 min: small demo matrix
python3 bench/ramusbench.py matrix --profile quick       # ~30 min, 2 reps
python3 bench/ramusbench.py matrix --profile standard    # ~6 h, one-axis sweeps, 3 reps
python3 bench/ramusbench.py matrix --profile full        # ~2 days, full cross product
python3 bench/ramusbench.py matrix --profile standard --dry-run     # show the plan + time estimate

# 5. look at the results (matrix/run write them automatically)
python3 bench/ramusbench.py report bench/results/<dir>
cat bench/results/<dir>/summary.txt
open bench/results/<dir>/charts/index.html
```

Other commands: `info` (environment metadata as JSON), `crosscheck` (validates `rbench` against
`redis-benchmark`), `build --client-only`. A killed or interrupted matrix continues with
`--resume bench/results/<dir>` (finished runs are skipped).

### Running against servers that are already running

```sh
python3 bench/ramusbench.py run --targets ramus-fast,redis \
    --connect ramus-fast=127.0.0.1:6380 --connect redis=127.0.0.1:6379 \
    --pid ramus-fast=<pid> --pid redis=<pid> --workload get --clients 8 --pipeline 16
```

External mode cannot restart the server between runs, so it cannot promise a clean slate. To
limit contamination every run puts a random 4-letter id into every key and deletes its own
keys afterwards (`--cleanup`). `--pid` is optional; without it server CPU/RSS are not
reported. **You** are responsible for the server's configuration (Redis persistence off!).

### Options (`run`; `matrix` accepts the scalar ones)

| Option | Default | Meaning |
|---|---|---|
| `--targets` | `ramus-safe,ramus-fast,redis` | `ramus` = both Ramus builds |
| `--workload` | `get` | `set`, `get`, `update`, `del`, `mixed-50-50`, `mixed-95-5`, `mixed:<read_pct>` |
| `--clients` | `8` | concurrent connections (one thread each); e.g. `1,2,4,8,16,32` |
| `--pipeline` | `1` | commands per batch; 1 = request/response; e.g. `1,16,64,256` |
| `--keys` | `100000` | dataset size / key range (`1000000` if RAM permits) |
| `--key-size` | `16` | key bytes |
| `--value-size` | `64` | bytes, or `small`=64, `medium`=256, `large`=1024 (key size 16 in all three) |
| `--warmup` / `--duration` | `10` / `30` | seconds; warm-up is never part of the results |
| `--reps` | `3` | repetitions per configuration |
| `--seed` | `42` | base seed, recorded in the results |
| `--max-set-keys`, `--max-set-mb` | `5000000`, `512` | budgets for the `set` workload (below) |
| `--verify-pct` | `100` | share of the dataset GET-verified before each run |
| `--reference` | `redis` | the target that comparisons are relative to |
| `--connect`, `--pid` | | external servers (above) |
| `--client-cpus`, `--server-cpus` | | Linux only: `taskset` CPU lists (never applied unless given) |
| `--resume DIR`, `--out DIR`, `--dry-run`, `--force` | | |

`rbench` itself can be used directly (`bench/build/rbench --help`).

## What is measured

* **Targets.** `ramus-safe` (ReleaseSafe: bounds/overflow checks on, the build `docs/SERVER.md`
  recommends), `ramus-fast` (ReleaseFast), `redis`. Both Ramus builds are measured because
  the safety checks have a visible cost.
* **Transport.** One TCP connection per client to `127.0.0.1`, `TCP_NODELAY` on the client.
* **Client model.** Closed loop: each client thread sends a batch of *P* commands in one
  write, reads *P* replies, repeats. Sending and receiving interleave when a batch is bigger
  than the socket buffers, so large pipelines cannot deadlock.
* **Same client for everyone.** `rbench` is the only load generator. Only four commands are
  used: `PING` (liveness), `GET`, `SET`, `DEL`.
* **Keys/values.** Keys are `class byte + zero-padded decimal id`, exactly `--key-size`
  bytes. Values are `--value-size` bytes: 8 hex digits identifying the key, then pseudo-random
  letters at a random offset (so every write differs).

### Workloads

| Workload | What the clients do |
|---|---|
| `set` | `SET` of **unique, never-before-written keys** (a global counter hands out ids, no overwrites). No prepopulation. |
| `get` | `GET` of uniformly random keys of the prepopulated range (also what "100% GET read-only" means). |
| `update` | `SET` of uniformly random existing keys with new values (dataset size stays constant). |
| `del` | `DEL` of every prepopulated key **exactly once**, in a scrambled (bijective) order. |
| `mixed-50-50`, `mixed-95-5`, `mixed:R` | `R`% `GET`, the rest `SET` overwriting existing keys; per-command coin flips. |

### Warm-up and the measured window

Time is split into **warm-up** and the **measured window**, back to back on the same
connections. A batch is attributed to the phase in which it **completes**; warm-up numbers are
recorded separately (`warmup` in the JSON) and never added to the measured results.
Throughput = measured successful ops / measured seconds. Server start, dataset
population and verification happen **before** the warm-up and are not timed as part of
anything. `set`/`del` use separate key ranges during warm-up so the measured phase starts
with the intended key budget.

### Early termination of `set` and `del`

Unique-key `SET` and once-only `DEL` cannot run forever on a machine with limited RAM or a finite
dataset, so these two workloads can end before `--duration`:

| Workload | Ends early when | `termination_reason` |
|---|---|---|
| `set` | the key budget `--max-set-keys` is spent | `key_budget` |
| `set` | the payload memory budget `--max-set-mb` (keys x (key+value size)) is spent | `memory_budget` |
| `del` | every one of the `--keys` prepopulated keys has been deleted (memory is **not** a condition for `del`) | `key_budget` |

Such runs are never mixed up with full-length runs. The result JSON has
`termination.early_terminated`, `termination.termination_reason`, the actual duration, the
number of successful operations and the `budget` block (limits, keys issued, which limit was
reached, whether the warm-up stream was truncated). The summary prints
`early:<reason>(<seconds>)` next to the row, and a comparison between runs that ended
differently is labelled "not comparable". Throughput of an early-terminated run is computed
over its real duration, but windows of a fraction of a second are noisy: for `del` use a
big `--keys` (the `quick`/`standard` profiles use 1,000,000) and treat `set`/`del` numbers
as indicative.

### Correctness of what is measured

Every reply is validated, nothing is silently ignored:

* `SET` must answer `+OK`; `DEL` must answer `:1`; `GET` must return a bulk string of
  exactly `--value-size` bytes whose first 8 bytes belong to the key. An error reply
  (`-ERR ...`), a null for an existing key, a wrong length/value, a protocol violation, a
  dropped connection or a 20 s timeout are **failed operations**, counted by kind
  (`error_replies`, `bad_replies`, `io_errors`, `protocol_errors`), with the first distinct
  error messages kept. Failures that surface after the window closes are still counted.
* A run with any failed operation, a failed connection, or no successful operation is
  `valid: false` and is excluded from the statistics (and listed at the end of the summary).
* **Equal datasets.** Both servers are prepopulated by the same code from the same seed; the
  client then `GET`s the dataset back (all of it by default) and compares an order-independent
  digest. Different digests, a missing key or a wrong value stop the run before it starts.
  The digest is in the results and is identical across targets for the same configuration.
* **After the run** a sample (up to 200,000 keys) is checked again: `set` keys exist, deleted
  keys are gone and the rest still there, overwritten keys are still well-formed.
* **No contamination.** In managed mode every repetition of every configuration for every
  target gets a **fresh server process** (RamusDB has no `FLUSHALL`; a restart is also the
  only way to give both servers the same cold allocator). Only one server is alive at a time.
* **Reproducibility.** The seed of a run is derived from the base seed, the configuration and
  the repetition number, and is **identical for both databases**; it is recorded per run. The
  order of the targets is rotated every repetition so slow drift (thermal throttling,
  background activity) is spread evenly instead of always hitting the same target.

The load generator itself is tested (`python3 -m unittest discover -s bench/tests -v`):
against a fake server that injects error replies, wrong values, missing keys, wrong `DEL`
results, dropped connections and hangs, each must be detected and make the run invalid;
budgets and termination flags are checked; 256 x 4 KiB pipelines do not deadlock; and
a test against a real Redis checks that the number of commands `rbench` claims equals
**exactly** the `total_commands_processed` Redis reports.

## Metrics

Per run (JSON `measure`, CSV `results.csv`): total / successful / failed operations (and
failed by kind and by command), operations per second (successful ops over the measured
window; also attempted ops/s), latency **avg, min, p50, p95, p99, p99.9, max** from a
log-linear histogram (<= 0.8% bucket error, 128 sub-buckets per power of two), a per-second
throughput timeline (shows throttling or hiccups), **client CPU** (rusage, in % of one core),
**server CPU** (process CPU time over the window, in % of one core) and **server RSS**
(baseline after start, after population, peak while measuring, at the end; plus Redis
`used_memory`).

Aggregation over repetitions (`summary.csv`, `summary.txt`): median, min, max and
coefficient of variation of throughput; median of each latency percentile (max = largest
max); counts of valid and early-terminated repetitions.

**Comparisons.** For each configuration and each target other than the reference:
`(target - reference) / reference` in % for throughput, p50, p95, p99, p99.9, plus a
verdict that is deliberately cautious: *"higher/lower throughput in every rep"* only if the
min..max ranges of the repetitions do not overlap, otherwise *"inconclusive (rep ranges
overlap)"*; fewer than 2 valid repetitions give *"no verdict"*; noisy (CV > 10%), different
termination, or < 3 repetitions are appended as notes. **Percentages for a single
configuration are not a ranking of the databases.**

Latency definition: per command. For pipeline depth P > 1 every command in a batch
experiences the round trip of the whole batch, which is what is recorded (once per command).

## Server configuration and fairness

| | RamusDB | Redis 8.x |
|---|---|---|
| Persistence | none (the server has none) | **off**: `save ""`, `appendonly no` (verified with `CONFIG GET`; the run aborts otherwise) |
| Threads | single engine caller behind one mutex (`docs/SERVER.md`, L40) | `io-threads 1` (classic single-threaded execution), pinned and recorded |
| Memory limit / eviction | none | `maxmemory 0` |
| Network | `--addr 127.0.0.1 --port <free>` | `bind 127.0.0.1`, `port <free>`, `protected-mode no` |
| Build | ReleaseSafe and ReleaseFast, `zig build -Doptimize=... -p bench/build/<target>` | Homebrew build, libc malloc on macOS |

Redis 8 can use more I/O threads and RamusDB's concurrency model may change; each
would be a different configuration and should be benchmarked and recorded as such, not folded
into this one. Everything not listed in `conf/redis.conf` is the stock Redis default.
Nothing in the database engine or server was changed for the benchmark.

**CPU placement.** macOS has no CPU affinity, and the development machine is a
laptop with 2 performance + 4 efficiency cores, so the client and the server share all cores
and the scheduler decides where each runs. This is why results at 8-32 clients are
contention-bound, and why the client CPU is reported. On Linux, `--client-cpus 0-3
--server-cpus 4` (taskset syntax) pins the load generator and the launched servers; it is
only applied when you pass it.

## Results directory

```
bench/results/<timestamp>-<label>/
  meta.json         machine, OS, CPU, cores, RAM, power state, RamusDB commit (+dirty flag), zig version,
                    binary hashes, Redis version + config file, client description, plan, argv
  runs.jsonl        one JSON object per run: config, seed, rbench output, server CPU/RSS samples, errors
  raw/*.json        rbench's own JSON per run
  logs/             server logs
  results.json      meta + all runs + aggregated summary + comparisons
  results.csv       one row per run (repetition)
  summary.csv       one row per (configuration, target): medians, ranges, diffs vs reference, verdict
  summary.txt       the terminal summary
  charts/*.svg      throughput / p50 / p99 vs clients, pipeline depth, value size, key count; index.html
```

## Extending

* **New workload**: add an `enum`, a case in `build_batch` (and in `parse_args`, the `need_dataset`
  logic, post-verify) in `client/rbench.c`; add a name in `parse_workload` in `ramusbench.py`.
* **New target**: add an entry to `TARGETS` and a branch in `Server.start`. Any RESP server that
  implements `PING/GET/SET/DEL` works (`--connect` needs no code at all).
* **New matrix**: copy a file in `profiles/`. `defaults` plus `sweeps` (each sweep is a cross
  product of its list-valued axes; identical configurations are deduplicated).

## Known limitations of the benchmark

See `LIMITATIONS.md`, section 8. The ones that matter most when reading numbers:
shared cores on this laptop (no pinning), closed-loop latency (coordinated omission),
batch-level latency for pipelines, short or early-terminated `set`/`del` windows, one
value size and a uniform key distribution per run, and laptop thermal/power state.
