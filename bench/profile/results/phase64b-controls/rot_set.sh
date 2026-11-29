#!/bin/sh
# Phase 6.4b control for the exclusive UPDATE / tryUpdateInPlace rows at 1M keys of the `set` harness
# (results/set/phase64b-ab): base (60fe821), new (integrated DEL), ctl (integrated tree with the call of
# deleteBelowShared made unreachable: `if (false and mode == .consume)`). Same method as
# results/phase63b-controls/rot4.sh: 15 runs, order rotated every run, full `timing 1000000 libc` each.
cd "$(dirname "$0")/../../../.."
D=bench/profile/results/phase64b-controls/${OUT:-rot_set}
mkdir -p $D
{ date; uptime; } > $D/env.txt
for k in $(seq 1 15); do
    case $((k % 3)) in 0) o="base new ctl" ;; 1) o="new ctl base" ;; 2) o="ctl base new" ;; esac
    for v in $o; do bench/build/profile/set_profile_$v timing 1000000 libc > $D/$v-run$k.txt; done
done
{ uptime; date; } >> $D/env.txt
echo done > $D/done
