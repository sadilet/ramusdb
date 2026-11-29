# Research documents

## Phase 7: branch net DIFF (closed 2026-11-30; DIFF deferred, not implemented)

**Start here:** [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md), the decision and a summary
of the findings. The documents below are kept as written. Their "next phase" recommendations are
superseded by the decision record.

### Documents, in the order they were written

| # | Document | What it is |
|---|---|---|
| 1 | [`DIFF_RESEARCH.md`](DIFF_RESEARCH.md) | Generic two-branch DIFF: algorithm, complexity, API, product value (analysis + model; no code) |
| 2 | [`DIFF_BENCHMARK_PLAN.md`](DIFF_BENCHMARK_PLAN.md) | Benchmark design for 1 (not run as such) |
| 3 | [`BRANCH_NET_DIFF_RESEARCH.md`](BRANCH_NET_DIFF_RESEARCH.md) | Narrowed to a derivative branch's net changes; the origin-root model (analysis) |
| 4 | [`BRANCH_NET_DIFF_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_BENCHMARK_PLAN.md) | Benchmark design for 3 |
| 5 | [`BRANCH_NET_DIFF_VALIDATION.md`](BRANCH_NET_DIFF_VALIDATION.md) | Phase 7a: origin-root prototype; pre-registered criteria, verdict (CONDITIONAL / strict NO-GO), methodology |
| 6 | [`BRANCH_NET_DIFF_BENCHMARK_RESULTS.md`](BRANCH_NET_DIFF_BENCHMARK_RESULTS.md) | Phase 7a measurements |
| 7 | [`BRANCH_NET_DIFF_LEDGER_RESEARCH.md`](BRANCH_NET_DIFF_LEDGER_RESEARCH.md) | Net-change ledger design, reconciliation, OOM / atomicity analysis |
| 8 | [`BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_PLAN.md) | Architecture study: pre-registered criteria |
| 9 | [`BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md`](BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md) | Architecture study measurements (A, B, B′) |
| 10 | [`BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md`](BRANCH_NET_DIFF_ARCHITECTURE_COMPARISON.md) | A vs B / B′ on ten dimensions; criteria verdicts |
| 11 | [`PHASE7_DIFF_DECISION.md`](PHASE7_DIFF_DECISION.md) | Closure and decision record |

### Experiment code (all outside `src/`; production is only read)

| Path | Purpose |
|---|---|
| `bench/profile/model_diff.py` | Shape model for 1 / 3 (not an implementation) |
| `bench/profile/harness/make_experiment_netdiff.py` | Generates the 7a trees `bench/build/profile/netdiff/{ctl,origin}/` from `src/engine/` |
| `bench/profile/harness/netdiff_profile.zig`, `netdiff_mutants.py` | 7a harness (selftest, diff, diffcol, mem, write, forkcost) and its mutation survey |
| `bench/profile/netdiff_bench.sh`, `summarize_netdiff.py` | 7a build / suite / summary |
| `bench/profile/harness/make_experiment_ledger.py` | Architecture study: reuses the 7a generator, adds `ledger/` (B) and `ledger_arr/` (B′) |
| `bench/profile/harness/archstudy_profile.zig`, `ledger_mutants.py` | Study harness for all engines (selftest with allocation-failure injection, sweep, diff, mem, write with latency, life) and the ledger mutation survey |
| `bench/profile/archstudy_bench.sh`, `archstudy_variant.sh`, `summarize_archstudy.py` | Study build / main suite / B′ suite / summary |

The generated trees and binaries live in the git-ignored `bench/build/profile/netdiff/` and are
rebuilt by the `build` commands. They are not evidence by themselves.

### Raw results

| Path | Contents |
|---|---|
| `bench/profile/results/netdiff/run1/` | 7a suite: `summary.md`; `write_*` / `forkcost` re-run after a harness stdout bug (L94); `childrw` arm and two repeats added later (`*_env.txt` say when) |
| `bench/profile/results/netdiff/prodsuite_on_origin_copy/` | Production `zig build test` on a copy with the origin engine: the three adaptation steps (269 → 272 → 276 / 284) |
| `bench/profile/results/netdiff/mutants_7a_rerun.txt` | 7a mutation survey, **regenerated** 2026-11-30 (the original output was lost with a session scratchpad); 10 / 10 |
| `bench/profile/results/archstudy/run1/` | Main study suite (prod, ctl, A, B): `summary.md` |
| `bench/profile/results/archstudy/run1/variant_arr/` | B′ suite with a same-session ctl and B |
| `bench/profile/results/archstudy/ledger_mutants.txt` | Ledger mutation survey (12 / 12) |

### Reproduce

```sh
bench/profile/netdiff_bench.sh build && bench/profile/netdiff_bench.sh all <dir>     # 7a
python3 bench/profile/harness/netdiff_mutants.py 20 500
bench/profile/archstudy_bench.sh build && bench/profile/archstudy_bench.sh all <dir> # study
bench/profile/archstudy_variant.sh <dir>                                             # B′
python3 bench/profile/harness/ledger_mutants.py 20 500 [ledger|ledger_arr]
python3 bench/profile/summarize_netdiff.py <dir>; python3 bench/profile/summarize_archstudy.py <dir>
```

Timing needs an otherwise idle machine on AC power (LIMITATIONS L55). Results in the reports came
from an Apple A18 Pro laptop that was not idle.
