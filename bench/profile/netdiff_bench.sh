#!/bin/sh
# Phase 7a net-DIFF validation (experiment; production is never modified).
#
#   netdiff_bench.sh build              generate the copies and compile four binaries
#   netdiff_bench.sh run <bin> <mode>   run one binary: prod | ctl | origin | origin_safe
#   netdiff_bench.sh all <out-dir>      the suite BRANCH_NET_DIFF_BENCHMARK_RESULTS.md reports
#
# build  runs harness/make_experiment_netdiff.py (writes bench/build/profile/netdiff/{ctl,origin}/
#        from src/engine/) and compiles harness/netdiff_profile.zig against
#          prod         src/engine/engine.zig (production, unmodified)          ReleaseFast
#          ctl          the generated verbatim copy (control for code generation) ReleaseFast
#          origin       the generated copy with origin_root retention + DIFF     ReleaseFast
#          origin_safe  the same, ReleaseSafe (safety checks on, for selftest)
# Summaries: python3 bench/profile/summarize_netdiff.py <out-dir>
# The machine should be otherwise idle (laptop on AC power); see LIMITATIONS.md L55.
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile/netdiff
BIN=$OUT/bin

[ $# -ge 1 ] || { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
cmd=$1; shift

build_one() { # name engine-path mode
    zig build-exe "-O$3" -fno-strip --dep engine -Mroot=bench/profile/harness/netdiff_profile.zig \
        -Mengine="$2" -lc --name "nd_$1" -femit-bin="$BIN/nd_$1"
    echo "built $BIN/nd_$1 ($3, $2)"
}

case "$cmd" in
build)
    mkdir -p "$BIN"
    echo "zig $(zig version)"
    python3 bench/profile/harness/make_experiment_netdiff.py
    cmp "$OUT/ctl/engine.zig" src/engine/engine.zig && cmp "$OUT/ctl/branch.zig" src/engine/branch.zig \
        && cmp "$OUT/ctl/index.zig" src/engine/index.zig && echo "ctl engine/branch/index are byte-identical to production"
    build_one prod src/engine/engine.zig ReleaseFast
    build_one ctl "$OUT/ctl/engine.zig" ReleaseFast
    build_one origin "$OUT/origin/engine.zig" ReleaseFast
    build_one origin_safe "$OUT/origin/engine.zig" ReleaseSafe ;;
run)
    b=$1; shift
    exec "$BIN/nd_$b" "$@" ;;
all)
    [ $# -ge 1 ] || { echo "usage: netdiff_bench.sh all <out-dir>" >&2; exit 2; }
    dir=$1
    mkdir -p "$dir"
    { date; zig version; uname -a; sysctl -n machdep.cpu.brand_string hw.memsize; pmset -g batt 2>/dev/null | head -1; uptime; git rev-parse HEAD; } > "$dir/env.txt"
    echo "== selftest";  "$BIN/nd_origin_safe" selftest --seeds 400 --ops 4000 --check-every 50 > "$dir/selftest.txt"
    echo "== diff";      "$BIN/nd_origin" diff --n 100k,1m --reps 7 > "$dir/diff.txt"
    echo "== diff 10m";  "$BIN/nd_origin" diff --n 10m --reps 3 --variants b0,b2 --scen untouched,noop1,upd01,upd1,fixed1k,upd10 > "$dir/diff_10m.txt"
    echo "== diffcol";   "$BIN/nd_origin" diffcol --reps 5 > "$dir/diffcol.txt"
    echo "== mem";       for b in ctl origin; do "$BIN/nd_$b" mem --n 1m > "$dir/mem_$b.txt"; done
    echo "== forkcost";  for r in 1 2 3; do for b in prod ctl origin; do "$BIN/nd_$b" forkcost --eng $b >> "$dir/forkcost.txt"; done; done
    echo "== write";     for r in 1 2 3 4 5; do
                             for b in prod ctl origin; do
                                 "$BIN/nd_$b" write --eng $b --op update >> "$dir/write_update.txt"
                                 "$BIN/nd_$b" write --eng $b --op delete >> "$dir/write_delete.txt"
                             done
                         done
    { date; uptime; } > "$dir/done"
    echo "done" ;;
*) echo "unknown command $cmd" >&2; exit 2 ;;
esac
