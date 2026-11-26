# bench/profile: SET / UPDATE / DEL measurements and before/after tooling

Tools used to find and verify the in-place UPDATE, DEL and INSERT work, kept so the numbers in
`bench/README.md` can be reproduced. They are separate from the general RamusDB-vs-Redis suite
(`bench/ramusbench.py`) but use the same load generator (`bench/build/rbench`) and Redis config.

Two levels of measurement:

| level | tool | what it measures |
|---|---|---|
| server (TCP) | `server_bench.py` | one `ramusdb-server` build (or several) and Redis under `rbench`, P=16, 1 and 8 clients |
| index / engine (in process) | `index_bench.sh` + `harness/*.zig` | ns per operation and allocations per operation, no network |

The server level is what the README numbers come from. The index level explains them.

## Run it

Needs `zig` 0.17.1, `python3`, a C compiler and `redis-server` on `PATH`. Build the load generator once:

```sh
python3 bench/ramusbench.py build        # bench/build/rbench and bench/build/ramus-fast
```

Server level. Baseline = the commit before the change, built from a plain checkout:

```sh
mkdir bench/build/src-base && git archive <commit> | tar -x -C bench/build/src-base
bench/profile/server_bench.py build base --src bench/build/src-base
bench/profile/server_bench.py build new                          # the working tree
bench/profile/server_bench.py run grow-1m --reps 5 --bin base --bin new     # + Redis
bench/profile/server_bench.py run update-1m --reps 5 --bin base --bin new
bench/profile/server_bench.py run del-1m --reps 5 --bin base --bin new
bench/profile/server_bench.py summary bench/profile/results/runs/<dir>      # re-print the medians
```

Scenarios: `grow-empty`, `grow-100k`, `grow-1m` (SET of new keys), `update-1m` (SET of existing
keys), `del-1m`, `del-3m`. Each run starts a fresh server; the target order rotates every
repetition; 5 repetitions take about 5 minutes per scenario. The machine must be otherwise idle.
Output goes to `results/runs/<time>-<scenario>/` (rbench JSON per run, `runs.json`, `summary.txt`).
Use `--out DIR` to choose it, `--no-redis` to skip Redis.

Index level:

```sh
bench/profile/index_bench.sh build set --name base --src bench/build/src-base   # also: del, update
bench/profile/index_bench.sh build set
bench/profile/index_bench.sh ab set 5 bench/profile/results/runs/my-ab          # base vs new, alternating
python3 bench/profile/summarize_index.py bench/profile/results/runs/my-ab base new
bench/profile/index_bench.sh run set timing 100000 libc                         # one binary, one report
```

The harnesses build against any checkout that has `src/engine/engine.zig`; rows for APIs that the
older source does not have (for example `Index.tryInsertInPlace`) are skipped in a baseline build.
Counts come from a generated, instrumented copy of `trie_index.zig`; every timing uses the
production module (see the header of each harness).

Profiling a live server (macOS `sample`), then analysing the sample file:

```sh
bench/profile/tools/server_sample.py set 8            # also: update <ramus|redis> <clients>, del [keys]
python3 bench/profile/tools/sample_analyze.py split FILE engine.set engine.del
python3 bench/profile/tools/sample_analyze.py threads FILE        # also: alloc-free, lines
```

## Layout

```
server_bench.py        server-level A/B/Redis runs (build / run / summary)
index_bench.sh         harness build / run / ab / matrix / move-matrix
summarize_index.py     medians and spreads of index-<variant>-<n>-run<k>.txt files
harness/               set_profile.zig, del_profile.zig, update_profile.zig and the generators of the
                       instrumented copies of trie_index.zig (make_*.py)
tools/                 server_sample.py (sample a live server), sample_analyze.py (read the samples)
reports/               UPDATE_REPORT.md, DEL_REPORT.md, SET_REPORT.md: the investigations (history)
results/               raw outputs, see below
```

## Results

Raw files are kept as produced. Older runs are not renamed inside their directory, so the file
names differ between studies (`server-grow-1m-base-c1-r1.json`, `grow-1m-base-c1-r1.json`).

| directory | contents |
|---|---|
| `results/set/inplace-ab/server/` | in-place INSERT, server level: `server-{grow-100k,grow-1m,update-1m}-{base,new,redis}-c{1,8}-r{1..5}.json`, logs, `server-summary-*.json` (the SET and UPDATE numbers in `bench/README.md`) |
| `results/set/inplace-ab/index/` | in-place INSERT, index level: 10 interleaved runs of base and new, `summary.txt` |
| `results/set/inplace-ab/superseded/` | earlier, smaller runs of the same study (`index-prefinal`, `index-5run`, `upd-ab-v1`), kept for the record |
| `results/set/investigation/` | the SET investigation before any change: allocator ablation, counts, samples, move model |
| `results/del/inplace-ab/` | in-place DEL, base vs inplace vs Redis: index runs and `server-*-k1000000-r*.json` (the DEL numbers in `bench/README.md`), summaries |
| `results/del/investigation/` | the DEL investigation before the change: index runs, Ramus vs Redis, one profile |
| `results/update/inplace-ab/` | in-place UPDATE before/after: `server-{baseline,opt}-c{1,8}-p16.json` (single runs, 100,000 keys), index runs `index-{baseline,opt}-*.txt` |
| `results/update/investigation/` | the UPDATE investigation (Ramus vs Redis, samples, timings) |
| `results/validation/` | short runs made with the consolidated tools after the cleanup (3 reps) |
| `results/runs/` | default output of `server_bench.py run` and `tools/server_sample.py` |

## Old script names

The investigations were first run with one script per question. They were merged without changing
parameters; the reports in `reports/` still use the old names.

| old | now |
|---|---|
| `run.sh` | `index_bench.sh build\|run update` |
| `run_set_index.sh` | `index_bench.sh matrix` |
| `run_set_move.sh` | `index_bench.sh move-matrix` |
| `run_insert_index.sh` | `index_bench.sh ab set` |
| `set_server.py`, `insert_server.py`, `run_insert_server.sh` | `server_bench.py run grow-*\|update-1m\|del-1m` |
| `del_server_compare.py compare`, `del_server_inplace.py` | `server_bench.py run del-1m\|del-3m` |
| `summarize_set_server.py` | `server_bench.py summary` |
| `summarize_set_index.py`, `summarize_del_index.py`, `summarize_insert_index.py` | `summarize_index.py` |
| `server_sample.py`, `set_server_sample.py`, `del_server_compare.py sample` | `tools/server_sample.py update\|set\|del` |
| `sample_split.py`, `sample_alloc_free.py`, `sample_lines.py`, `classify_server_sample.py` | `tools/sample_analyze.py split\|alloc-free\|lines\|threads` |
| `update_profile.zig`, `del_profile.zig`, `set_profile.zig`, `make_*.py` | `harness/` |
| `REPORT.md` | `reports/UPDATE_REPORT.md` |
