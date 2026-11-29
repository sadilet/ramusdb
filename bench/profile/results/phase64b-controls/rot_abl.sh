#!/bin/sh
# Phase 6.4b layout ablation for the exclusive UPDATE rows of the `set` harness at 1M keys:
#   base      60fe821
#   new       integrated DEL
#   statsend  integrated DEL with Stats.suffix_deletes moved to the END of Stats (existing offsets kept)
#   statsonly 60fe821 plus only the field Stats.suffix_deletes (where the integrated tree has it); no code change
# 12 runs, order rotated every run, full `timing 1000000 libc` each (as rot_set.sh / phase63b rot4.sh).
cd "$(dirname "$0")/../../../.."
D=bench/profile/results/phase64b-controls/rot_abl
mkdir -p $D
{ date; uptime; } > $D/env.txt
for k in $(seq 1 12); do
    case $((k % 4)) in 0) o="base new statsend statsonly" ;; 1) o="new statsend statsonly base" ;; 2) o="statsend statsonly base new" ;; *) o="statsonly base new statsend" ;; esac
    for v in $o; do bench/build/profile/set_profile_$v timing 1000000 libc > $D/$v-run$k.txt; done
done
{ uptime; date; } >> $D/env.txt
echo done > $D/done
