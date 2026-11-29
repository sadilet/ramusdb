#!/bin/sh
# Phase 7 architecture study, variant B' (ledger on an array hash map, no tombstones), run after the
# main suite: correctness gates, mutation survey, and write / latency / DIFF / memory interleaved with
# fresh ctl runs as the same-session reference.   usage: archstudy_variant.sh <out-dir>
set -eu
cd "$(dirname "$0")/../.."
BIN=bench/build/profile/netdiff/abin
dir=$1
mkdir -p "$dir"
{ date; uptime; git rev-parse HEAD; } > "$dir/env.txt"
"$BIN/as_ledgerarr_safe" selftest --seeds 300 --ops 3000 --check-every 50 --fail-pct 10 > "$dir/selftest.txt"
"$BIN/as_ledgerarr_safe" sweep --seeds 10 --ops 60 > "$dir/sweep.txt"
python3 bench/profile/harness/ledger_mutants.py 20 500 ledger_arr > "$dir/mutants.txt" 2>&1
for r in 1 2 3 4 5; do
    for b in ctl ledgerarr ledger; do
        "$BIN/as_$b" write --eng $b --op update >> "$dir/write_update.txt"
        "$BIN/as_$b" write --eng $b --op delete >> "$dir/write_delete.txt"
    done
done
for r in 1 2 3; do
    for b in ctl ledgerarr; do
        "$BIN/as_$b" write --eng $b --op update --arms base,fork,repeat,revert,childrw --lat 1 --writes 300k --ckpts 1k,10k,100k,300k >> "$dir/lat_update.txt"
        "$BIN/as_$b" write --eng $b --op delete --arms base,fork,delre --lat 1 --ckpts 1k,10k,100k,300k >> "$dir/lat_delete.txt"
    done
done
"$BIN/as_ledgerarr" diff --n 100k,1m --reps 7 > "$dir/diff.txt"
"$BIN/as_ledgerarr" diff --n 10m --reps 3 --scen untouched,upd01,upd1,upd10,noop1,setback1,churn1 > "$dir/diff_10m.txt"
for b in ctl ledgerarr; do "$BIN/as_$b" mem --n 1m >> "$dir/mem.txt"; done
for r in 1 2 3; do for b in ctl ledgerarr; do "$BIN/as_$b" life --eng $b --reps 3 >> "$dir/life.txt"; done; done
{ date; uptime; } > "$dir/done"
echo done
