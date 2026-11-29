# bench/profile: SET / UPDATE / DEL measurements and before/after tooling

Tools used to find and verify the in-place UPDATE, DEL and INSERT work, kept so the numbers in
`bench/README.md` can be reproduced. They are separate from the general RamusDB-vs-Redis suite
(`bench/ramusbench.py`) but use the same load generator (`bench/build/rbench`) and Redis config.

Two levels of measurement:

| level | tool | what it measures |
|---|---|---|
| server (TCP) | `server_bench.py` | one `ramusdb-server` build (or several) and Redis under `rbench`, P=16, 1 and 8 clients |
| index / engine (in process) | `index_bench.sh` + `harness/*.zig` | ns per operation and allocations per operation, no network |
| branches (in process) | `branch_bench.sh` + `harness/branch_profile.zig` | fork cost, writes after a fork, recovery of in-place mutation, memory per branch, discarding (Phase 6.2, `reports/BRANCH_REPORT.md`) |
| COW write cost (in process) | `cow_bench.sh` + `harness/cow_profile.zig` | exact per-write counts of a shared-path write, timing by path class, and the shared-suffix experiment; runs on generated copies of `trie_index.zig` (Phase 6.3, `reports/COW_REPORT.md`) |
| shared-path DEL (in process) | `del_cow_bench.sh` + `harness/del_cow_profile.zig` | exact per-DEL counts on a fork by path class and collapse, timing, and the shared-suffix DEL experiment with differential fuzz and OOM sweep; runs on generated copies of `trie_index.zig` (Phase 6.4, `reports/DEL_COW_REPORT.md`) |
| branch net DIFF, Phase 7 (in process, research only) | `netdiff_bench.sh` + `harness/netdiff_profile.zig` (7a, origin root); `archstudy_bench.sh` / `archstudy_variant.sh` + `harness/archstudy_profile.zig` (origin root vs net-change ledger) | prototype DIFF latency, retained memory and write-path impact on generated copies of the engine; DIFF is deferred and not in production (`docs/research/README.md`, `docs/research/PHASE7_DIFF_DECISION.md`) |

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

Branch economics (Phase 6.2): fork cost, post-fork writes uniform and Zipf, memory, many branches, discard:

```sh
bench/profile/branch_bench.sh build
bench/profile/branch_bench.sh all bench/profile/results/branch/run3        # about 2.5 minutes, 1M keys
python3 bench/profile/summarize_branch.py bench/profile/results/branch/run3
bench/profile/branch_bench.sh run diverge --n 1m --dists zipf --arms base,fork,drop --reps 3   # one question
```

The harness uses only `Stats` and `census` from production, plus a counting allocator of its own; timing
and memory are separate passes (see `reports/BRANCH_REPORT.md`, "How far to trust the numbers").

COW write cost (Phase 6.3): what a write on a shared path does, and an experiment that avoids copying the exclusively owned part of the path (experiment copies only, production is not modified):

```sh
bench/profile/cow_bench.sh build                       # generates bench/build/profile/trie_index_cow_{count,time}.zig and compiles
bench/profile/cow_bench.sh run selftest --ops 200k     # differential fuzz of the experiment against the production fallback
bench/profile/cow_bench.sh all bench/profile/results/cow/run3          # about 5 minutes, 1M keys
python3 bench/profile/summarize_cow.py bench/profile/results/cow/run3/time.txt
python3 bench/profile/fit_cow_cost.py bench/profile/results/cow/run3/counts.txt bench/profile/results/cow/run3/time.txt
python3 bench/profile/model_fanout.py                  # path size of a 2^b-way trie (model, not an implementation)
```

## Layout

```
server_bench.py        server-level A/B/Redis runs (build / run / summary)
index_bench.sh         harness build / run / ab / matrix / move-matrix
branch_bench.sh        branch-economics harness: build / run / all (Phase 6.2)
summarize_branch.py    tables from branch_bench.sh output
cow_bench.sh           COW-cost harness: build / run / all (Phase 6.3)
summarize_cow.py       medians and spreads of the cow_profile `time` records
compare_branch_ab.py   before/after tables of two sets of branch_bench.sh all runs (Phase 6.3b: `base=<dirs> new=<dirs>`)
del_cow_bench.sh       shared-path DEL harness: build [--src] [--copies] [--name] / run / all (Phase 6.4, 6.4b)
summarize_del_cow.py   tables and the cost fit of a del_cow_bench.sh run directory (Phase 6.4)
compare_del_ab.py      before/after of production Engine.del from del_cow_profile passes (Phase 6.4b)
summarize_del_rot.py   exclusive-DEL gate: base / new / ctl rotation (Phase 6.4b)
rot_compare.py         per-run listing of rotation experiments (set_profile binaries), shows bimodal results (Phase 6.3b)
fit_cow_cost.py        least-squares ns per slot copied from the counts and timings
model_fanout.py        path size of a 2^b-way hash trie over random hashes (model)
summarize_index.py     medians and spreads of index-<variant>-<n>-run<k>.txt files
harness/               set_profile.zig, del_profile.zig, update_profile.zig, branch_profile.zig, cow_profile.zig
                       and the generators of the instrumented / experiment copies of trie_index.zig (make_*.py)
tools/                 server_sample.py (sample a live server), sample_analyze.py (read the samples)
reports/               UPDATE_REPORT.md, DEL_REPORT.md, SET_REPORT.md: the investigations (history); BRANCH_REPORT.md (Phase 6.2), COW_REPORT.md (Phase 6.3)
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
| `results/branch/run1/`, `run2/` | Phase 6.2: raw `R ...` records of every mode (`fork`, `diverge`, `insert`, `branches`, `branches-parent`, `discard-dev`, `discard-main`), `env.txt`, `summary.md`; `run1` is the reported run, `run2` a repeat |
| `results/branch/phase63b/` | Phase 6.3b, integrated `Engine.set`: `new1`, `base1`, `base2`, `new2` (full `branch_bench.sh all` runs, order new, base, base, new; `run_final.sh`), `compare.md` (`compare_branch_ab.py`), `mutation_survey.py` and `.txt`. `results/branch/phase63b-inl-variant/` is the same set for the first version without `noinline` (kept as a record) |
| `results/{update,set,del}/phase63b-ab/` | Phase 6.3b: `index_bench.sh ab`, 7 runs, 100k and 1M keys, base vs integrated (`summarize_index.py <dir> base new`) |
| `results/phase63b-controls/` | Phase 6.3b: the first (inlined) version's `ab` runs and the control experiments `rot3` (base, inlined, control with the suffix call unreachable) and `rot4` (base, `noinline`, inlined); scripts `rot3.sh`, `rot4.sh`; read with `rot_compare.py` |
| `results/cow/` | Phase 6.3: `counts.txt` (exact per-write counts, `R path`, `R audit`), `counts_insert.txt`, `time.txt` (6 variants, 6 stages, uniform and Zipf), `time_insert.txt`, `time_smp.txt`, `time_full1m.txt`, `bykt.txt`, `selftest.txt`, `env.txt`. Produced by the commands of `cow_bench.sh all`, run one by one into this directory |
| `results/delcow/` | Phase 6.4: `run1` (reported: selftest, counts, time, bykt, `time_soloexp_*`), `run2` (contaminated, kept), `run3` (repeat); see its `README.md` |
| `results/delcow/phase64b/` | Phase 6.4b, integrated `Engine.del`: `run_final.sh` (every benchmark of the final code, sequential), `run_ab.sh` (DEL before/after, passes `new1 base1 base2 new2`, `compare.md`), `rot_excl.sh` + `rot_final/` (exclusive-DEL gate, base / new / ctl, 30 rotations), `audit-{base,new}.txt` (reclamation audit), `pre-adjustment/` (the same runs of the first integrated version, before `Stats.suffix_deletes` was moved to the end of `Stats`) |
| `results/phase64b-controls/` | Phase 6.4b: `rot_set.sh` + `rot_set/` (SET/GET rows of the `set` harness, base / new / ctl, 15 rotations, final code), `rot_set-pre-adjustment/`, `rot_abl.sh` + `rot_abl/` (layout ablation: base, new, `statsend`, `statsonly`) |
| `results/{del,set}/phase64b-ab/` | Phase 6.4b: `index_bench.sh ab del|set`, 7 runs, 100k and 1M keys, final code (`summary.txt`); `*-pre-adjustment/` the first integrated version; `results/del/phase64b/` the mutation survey |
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
