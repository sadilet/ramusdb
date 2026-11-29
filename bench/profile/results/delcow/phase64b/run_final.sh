#!/bin/sh
# Phase 6.4b: every benchmark of the final code, one after the other (nothing overlaps):
#   1. DEL before/after, ABBA (run_ab.sh)               -> delcow/phase64b/{new1,base1,base2,new2}, compare.md
#   2. exclusive-DEL gate, base/new/ctl rotation, 30x   -> delcow/phase64b/rot_final
#   3. SET/GET control, base/new/ctl rotation, 15x      -> phase64b-controls/rot_set
#   4. index_bench ab del / ab set, 7 runs              -> del/phase64b-ab, set/phase64b-ab
#   5. reclamation audit of Engine.del, base and new    -> delcow/phase64b/audit-{base,new}.txt
set -eu
cd "$(dirname "$0")/../../../../.."
P=bench/profile/results
{ date; uptime; pmset -g batt | head -2; } > $P/delcow/phase64b/env_final.txt
$P/delcow/phase64b/run_ab.sh
python3 bench/profile/compare_del_ab.py $P/delcow/phase64b > $P/delcow/phase64b/compare.md
REPS=30 OUT=rot_final $P/delcow/phase64b/rot_excl.sh
python3 bench/profile/summarize_del_rot.py $P/delcow/phase64b/rot_final/rot.txt > $P/delcow/phase64b/rot_final/summary.md
$P/phase64b-controls/rot_set.sh
python3 bench/profile/rot_compare.py $P/phase64b-controls/rot_set base new ctl > $P/phase64b-controls/rot_set/summary.txt
bench/profile/index_bench.sh ab del 7 $P/del/phase64b-ab
python3 bench/profile/summarize_index.py $P/del/phase64b-ab base new > $P/del/phase64b-ab/summary.txt
bench/profile/index_bench.sh ab set 7 $P/set/phase64b-ab
python3 bench/profile/summarize_index.py $P/set/phase64b-ab base new > $P/set/phase64b-ab/summary.txt
for b in base new; do
    bin=bench/build/profile/del_cow_profile_$b
    {
        "$bin" time --n 1m --stages 0,10k,100k,1m --variants prod,prod_solo --reps 1 --audit 1
        "$bin" time --n 1m --warm del --stages 100k --dists uniform --variants prod --reps 1 --audit 1
        "$bin" time --n 1m --stages 0 --m 1m --dists uniform --variants prod --reps 1 --audit 1
    } > /dev/null # (superseded: three positional writers into one file overwrote each other; see audit-*-{main,wdel,drain}.txt)
done
{ uptime; date; } >> $P/delcow/phase64b/env_final.txt
echo ALL DONE
