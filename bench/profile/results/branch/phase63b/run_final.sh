#!/bin/sh
# Phase 6.3b, final measurements of the integrated Engine.set (shared-suffix, `noinline setBelowShared`).
#   1. full branch suite, ABBA order: new, base, base, new
#   2. index_bench.sh ab update|set|del, 7 runs, alternating order, 100k and 1M keys
# The machine must be otherwise idle.
set -u
cd "$(dirname "$0")/../../../../.."
R=bench/profile/results/branch/phase63b
for step in new1:new base1:base base2:base new2:new; do
    d=${step%%:*}
    n=${step##*:}
    echo "### $d ($n) $(date)"
    bench/profile/branch_bench.sh all --name "$n" "$R/$d" 2>&1 || true
done
for h in update set del; do
    echo "### index ab $h $(date)"
    bench/profile/index_bench.sh ab "$h" 7 "bench/profile/results/$h/phase63b-ab" 2>&1 | tail -1
done
echo "### ALL DONE $(date)"
