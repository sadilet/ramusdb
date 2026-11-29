#!/bin/sh
# Phase 6.4b: is the slow mode of the exclusive UPDATE row (set harness, 1M keys) a property of the code?
# new = the final working tree; final64 = the same files copied to bench/build/src-final64 (same machine code,
# different embedded source path); statsend = the ablation build (same machine code); base = 60fe821.
# 8 runs, order rotated every run.
cd "$(dirname "$0")/../../../.."
D=bench/profile/results/phase64b-controls/rot_path
mkdir -p $D
{ date; uptime; } > $D/env.txt
for k in $(seq 1 8); do
    case $((k % 4)) in 0) o="base new final64 statsend" ;; 1) o="new final64 statsend base" ;; 2) o="final64 statsend base new" ;; *) o="statsend base new final64" ;; esac
    for v in $o; do bench/build/profile/set_profile_$v timing 1000000 libc > $D/$v-run$k.txt; done
done
{ uptime; date; } >> $D/env.txt
