#!/bin/sh
# Control experiment for the bimodal "UPDATE existing (Engine.set, exclusive, in place)" row at 1M keys:
# base (HEAD), new (integrated), ctl (integrated tree with the shared-suffix call disabled, see
# LIMITATIONS.md); 15 runs, order rotated every run, full `timing 1000000 libc` run each.
cd "$(dirname "$0")/../../../.."
D=bench/profile/results/phase63b-controls/rot3
mkdir -p $D
for k in $(seq 1 15); do
    case $((k % 3)) in 0) o="base new ctl" ;; 1) o="new ctl base" ;; 2) o="ctl base new" ;; esac
    for v in $o; do bench/build/profile/set_profile_$v timing 1000000 libc > $D/$v-run$k.txt; done
done
echo done > $D/done
