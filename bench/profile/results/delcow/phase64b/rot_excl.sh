#!/bin/sh
# Phase 6.4b exclusive-DEL gate: unforked Engine.del (arm prod_solo) of base (60fe821), new (integrated)
# and ctl (new with the call of deleteBelowShared made unreachable: `if (false and mode == .consume)`;
# only valid for unforked DELs). 15 repetitions, the binary order rotating every repetition (as the
# rot3 / rot4 experiments of Phase 6.3b); every call builds its state afresh. Env: REPS (default 15),
# OUT (sub-directory, default rot). rot/ = first run (15 reps, 4 cells); rot2/ = REPS=30 OUT=rot2 (5 cells).
set -eu
cd "$(dirname "$0")/../../../../.."
D=bench/profile/results/delcow/phase64b/${OUT:-rot}
mkdir -p "$D"
{ date; uptime; } > "$D/env.txt"
: > "$D/rot.txt"
for rep in $(seq 0 $((${REPS:-15} - 1))); do
    case $((rep % 3)) in
    0) order="base new ctl" ;;
    1) order="new ctl base" ;;
    *) order="ctl base new" ;;
    esac
    for b in $order; do
        bin=bench/build/profile/del_cow_profile_$b
        for cfg in "--n 1m --dists uniform" "--n 1m --dists zipf" "--n 100k --dists uniform" "--n 100k --dists zipf" "--n 1m --dists uniform --op miss"; do
            # shellcheck disable=SC2086
            "$bin" time $cfg --stages 0 --m 20000 --variants prod_solo --reps 1 | grep '^R time' | sed "s/^R time /R time bin=$b rot=$rep /" >> "$D/rot.txt"
        done
    done
done
{ uptime; date; } >> "$D/env.txt"
