#!/bin/sh
# Phase 6.4b adjustment experiment: base / new (fused walk) / ctl (fused, shared call unreachable) / probe
# (exclusive walk without the shared-route call, then a separate re-walk for shared paths; experiment copy in
# bench/build/src-probe64). 30 repetitions, order rotated; exclusive (prod_solo) and forked (prod) cells.
set -eu
cd "$(dirname "$0")/../../../../.."
D=bench/profile/results/delcow/phase64b/rot_probe
mkdir -p "$D"
{ date; uptime; } > "$D/env.txt"
: > "$D/rot.txt"
for rep in $(seq 0 29); do
    case $((rep % 4)) in 0) o="base new ctl probe" ;; 1) o="new ctl probe base" ;; 2) o="ctl probe base new" ;; *) o="probe base new ctl" ;; esac
    for b in $o; do
        bin=bench/build/profile/del_cow_profile_$b
        for cfg in "--n 1m --dists uniform" "--n 1m --dists zipf" "--n 100k --dists uniform" "--n 100k --dists zipf" "--n 1m --dists uniform --op miss"; do
            # shellcheck disable=SC2086
            "$bin" time $cfg --stages 0 --m 20000 --variants prod_solo --reps 1 | grep '^R time' | sed "s/^R time /R time bin=$b rot=$rep /" >> "$D/rot.txt"
        done
        if [ "$b" != ctl ]; then # ctl is only valid unforked
            for cfg in "--n 1m --dists uniform --stages 10k" "--n 1m --dists uniform --stages 100k"; do
                # shellcheck disable=SC2086
                "$bin" time $cfg --variants prod --reps 1 | grep '^R time' | sed "s/^R time /R time bin=$b rot=$rep /" >> "$D/rot.txt"
            done
        fi
    done
done
{ uptime; date; } >> "$D/env.txt"
