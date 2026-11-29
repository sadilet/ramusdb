#!/bin/sh
# Phase 7 architecture study: origin root (A) vs net-change ledger (B). Experiment; production is never modified.
#
#   archstudy_bench.sh build             generate the trees and compile six binaries
#   archstudy_bench.sh run <bin> <mode>  bin: prod | ctl | origin | ledger | ledgerarr | origin_safe | ledger_safe | ledgerarr_safe
#   archstudy_bench.sh all <out-dir>     the suite BRANCH_NET_DIFF_LEDGER_BENCHMARK_RESULTS.md reports
#
# build  runs harness/make_experiment_ledger.py (bench/build/profile/netdiff/{ctl,origin,ledger}/; ctl and
#        origin are the unchanged Phase 7a trees) and compiles harness/archstudy_profile.zig against
#        src/engine (prod), ctl, origin, ledger (ReleaseFast) and origin, ledger (ReleaseSafe).
# Summaries: python3 bench/profile/summarize_archstudy.py <out-dir>
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile/netdiff
BIN=$OUT/abin

[ $# -ge 1 ] || { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
cmd=$1; shift

build_one() { # name engine-path mode
    zig build-exe "-O$3" -fno-strip --dep engine -Mroot=bench/profile/harness/archstudy_profile.zig \
        -Mengine="$2" -lc --name "as_$1" -femit-bin="$BIN/as_$1"
    echo "built $BIN/as_$1 ($3, $2)"
}

case "$cmd" in
build)
    mkdir -p "$BIN"
    echo "zig $(zig version)"
    (cd bench/profile/harness && python3 make_experiment_ledger.py)
    cmp "$OUT/ctl/engine.zig" src/engine/engine.zig && cmp "$OUT/ctl/branch.zig" src/engine/branch.zig \
        && echo "ctl engine/branch are byte-identical to production"
    build_one prod src/engine/engine.zig ReleaseFast
    build_one ctl "$OUT/ctl/engine.zig" ReleaseFast
    build_one origin "$OUT/origin/engine.zig" ReleaseFast
    build_one ledger "$OUT/ledger/engine.zig" ReleaseFast
    build_one ledgerarr "$OUT/ledger_arr/engine.zig" ReleaseFast
    build_one ledgerarr_safe "$OUT/ledger_arr/engine.zig" ReleaseSafe
    build_one origin_safe "$OUT/origin/engine.zig" ReleaseSafe
    build_one ledger_safe "$OUT/ledger/engine.zig" ReleaseSafe ;;
run)
    b=$1; shift
    exec "$BIN/as_$b" "$@" ;;
all)
    [ $# -ge 1 ] || { echo "usage: archstudy_bench.sh all <out-dir>" >&2; exit 2; }
    dir=$1
    mkdir -p "$dir"
    { date; zig version; uname -a; sysctl -n machdep.cpu.brand_string hw.memsize; pmset -g batt 2>/dev/null | head -1; uptime; git rev-parse HEAD; } > "$dir/env.txt"
    echo "== selftest";  for b in ledger_safe origin_safe; do "$BIN/as_$b" selftest --seeds 300 --ops 3000 --check-every 50 --fail-pct 10 >> "$dir/selftest.txt"; done
    echo "== sweep";     for b in ledger_safe origin_safe; do "$BIN/as_$b" sweep --seeds 10 --ops 60 >> "$dir/sweep.txt"; done
    echo "== diff";      for b in ledger origin; do "$BIN/as_$b" diff --n 100k,1m --reps 7 >> "$dir/diff.txt"; done
    echo "== diff 10m";  for b in ledger origin; do "$BIN/as_$b" diff --n 10m --reps 3 --scen untouched,upd01,upd1,upd10,noop1,setback1,churn1 >> "$dir/diff_10m.txt"; done
    echo "== mem";       for b in ctl origin ledger; do "$BIN/as_$b" mem --n 1m >> "$dir/mem.txt"; done
    echo "== life";      for r in 1 2 3; do for b in prod ctl origin ledger; do "$BIN/as_$b" life --eng $b --reps 3 >> "$dir/life.txt"; done; done
    echo "== write";     for r in 1 2 3 4 5; do
                             for b in prod ctl origin ledger; do
                                 "$BIN/as_$b" write --eng $b --op update >> "$dir/write_update.txt"
                                 "$BIN/as_$b" write --eng $b --op delete >> "$dir/write_delete.txt"
                             done
                         done
    echo "== latency";   for r in 1 2 3; do
                             for b in ctl origin ledger; do
                                 "$BIN/as_$b" write --eng $b --op update --arms base,fork,repeat,revert,childrw --lat 1 --writes 300k --ckpts 1k,10k,100k,300k >> "$dir/lat_update.txt"
                                 "$BIN/as_$b" write --eng $b --op delete --arms base,fork,delre --lat 1 --ckpts 1k,10k,100k,300k >> "$dir/lat_delete.txt"
                             done
                         done
    { date; uptime; } > "$dir/done"
    echo "done" ;;
*) echo "unknown command $cmd" >&2; exit 2 ;;
esac
