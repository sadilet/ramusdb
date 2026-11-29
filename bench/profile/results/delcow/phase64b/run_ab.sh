#!/bin/sh
# Phase 6.4b before/after of Engine.del (production engine): base = commit 60fe821 (before 6.4b),
# new = the integrated working tree; both binaries link the same generated copies (from 60fe821),
# so the `base` / `suffix` copy arms are the same code in every pass (noise control).
# Order new, base, base, new (as results/branch/phase63b/run_final.sh). Binaries: del_cow_bench.sh
# build --src <base> --copies <base> --name base; build --copies <base> --name new.
set -eu
cd "$(dirname "$0")/../../../../.."
D=bench/profile/results/delcow/phase64b
for pass in new1 base1 base2 new2; do
    b=${pass%?}
    bin=bench/build/profile/del_cow_profile_$b
    out=$D/$pass
    mkdir -p "$out"
    { date; uptime; } > "$out/env.txt"
    "$bin" time --n 1m --stages 0,1k,10k,100k,300k,1m --variants prod_solo,prod,base,suffix --reps 5 > "$out/time.txt"
    "$bin" time --n 100k --stages 0,1k,10k,100k --variants prod_solo,prod --reps 5 > "$out/time_100k.txt"
    "$bin" time --n 1m --warm del --stages 0,10k,100k,300k --dists uniform --variants prod_solo,prod --reps 5 > "$out/time_wdel.txt"
    "$bin" time --n 1m --op miss --stages 0,10k,100k,1m --dists uniform --variants prod_solo,prod --reps 5 > "$out/time_miss.txt"
    "$bin" time --n 1m --stages 0 --m 100k --dists uniform --variants prod_solo,prod --reps 3 > "$out/time_batch100k.txt"
    "$bin" time --n 1m --stages 0 --m 1m --dists uniform --variants prod_solo,prod --reps 3 > "$out/time_drain1m.txt"
    { uptime; date; } >> "$out/env.txt"
    echo "$pass done"
done
