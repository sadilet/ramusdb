#!/bin/sh
# ABBA order of the full branch suite: new, base, base, new (same binary pair, same machine state)
set -eu
cd "$(dirname "$0")/../../../../.."
R=bench/profile/results/branch/phase63b-inl-variant
for step in new1:new base1:base base2:base new2:new; do
  d=${step%%:*}; n=${step##*:}
  echo "### $d ($n) $(date)"
  bench/profile/branch_bench.sh all --name $n $R/$d 2>&1 || true
done
echo "### ALL DONE $(date)"
