# Phase 6.4 shared-path DEL investigation: raw results

Produced by `bench/profile/del_cow_bench.sh` (harness `harness/del_cow_profile.zig`, generated copies from
`harness/make_experiment_del.py`); read with `python3 bench/profile/summarize_del_cow.py <dir>`. Report:
`bench/profile/reports/DEL_COW_REPORT.md`.

| dir | contents |
|---|---|
| `run1/` | the reported run: `del_cow_bench.sh all` (selftest, counts, time, bykt) plus `time_soloexp_*.txt` (exclusive DEL through the experiment entry point, 15 reps), `summary.md` |
| `run2/` | repeat of `time.txt` and `time_drain1m.txt`. **Contaminated**: two XProtect scanners ran at about 85% CPU each during it (triggered by freshly built binaries); kept as a record, not used |
| `run3/` | clean repeat of `time.txt` and `time_drain1m.txt` (load average 1.5); absolute times about 10-20% above run1 in every arm including the unchanged `solo` control (session drift), ratios reproduce run1 |
