#!/bin/sh
# Branch-economics harness (Phase 6.2): fork cost, write divergence, many branches, discard.
#
#   branch_bench.sh build [--name NAME] [--src DIR]
#   branch_bench.sh run   [--name NAME] <mode> [harness options]      (see: run --help)
#   branch_bench.sh all   <out-dir> [--quick]
#
# build  compiles harness/branch_profile.zig against the engine of this checkout (or of another
#        one with --src) with ReleaseFast into bench/build/profile/branch_profile_<NAME>.
#        The harness links the unmodified Engine and uses only instrumentation that exists in
#        production (Stats, census); see the header of branch_profile.zig.
# run    runs one mode and prints `R <kind> key=value ...` records (stdout).
# all    runs the whole suite that BRANCH_REPORT.md reports, one output file per mode, and then
#        the summary: python3 bench/profile/summarize_branch.py <out-dir>
#        --quick uses 100k keys and 2 repetitions (a few minutes, for checking the setup).
#
# The machine must be otherwise idle (laptop on AC power); see LIMITATIONS.md L55 and L78-L81.
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile

[ $# -ge 1 ] || { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
cmd=$1; shift
name=new src=.
while [ $# -gt 0 ]; do
    case "$1" in
    --name) name=$2; shift 2 ;;
    --src) src=$2; shift 2 ;;
    *) break ;;
    esac
done
bin="$OUT/branch_profile_$name"

case "$cmd" in
build)
    mkdir -p "$OUT"
    echo "zig $(zig version), engine $src"
    zig build-exe -OReleaseFast -fno-strip --dep engine \
        -Mroot=bench/profile/harness/branch_profile.zig -Mengine="$src/src/engine/engine.zig" \
        -lc --name "branch_profile_$name" -femit-bin="$bin"
    echo "built $bin" ;;
run)
    [ -x "$bin" ] || { echo "$bin missing: branch_bench.sh build" >&2; exit 1; }
    exec "$bin" "$@" ;;
all)
    [ $# -ge 1 ] || { echo "usage: branch_bench.sh all <out-dir> [--quick]" >&2; exit 2; }
    dir=$1; shift
    [ -x "$bin" ] || { echo "$bin missing: branch_bench.sh build" >&2; exit 1; }
    mkdir -p "$dir"
    if [ "${1:-}" = "--quick" ]; then
        N=100k; REPS=2; SIZES=1k,10k,100k; FORKS=300
        CK=100,1k,10k,100k; DROP=1k; KS=1,10; WS=100,1k
    else
        N=1m; REPS=5; SIZES=1k,10k,100k,1m,5m; FORKS=1000
        CK=100,300,1k,3k,10k,30k,100k,300k,1m; DROP=10k; KS=1,10,100; WS=100,1k,10k
    fi
    { date; zig version; uname -a; pmset -g batt 2>/dev/null | head -1; } > "$dir/env.txt"
    echo "== fork";      "$bin" fork --sizes $SIZES --forks $FORKS --reps $REPS > "$dir/fork.txt"
    echo "== diverge";   "$bin" diverge --n $N --ckpts $CK --drop-at $DROP --reps $REPS --pass both > "$dir/diverge.txt"
    echo "== insert";    "$bin" diverge --n $N --op insert --ckpts $CK --drop-at $DROP --reps $REPS --pass both > "$dir/insert.txt"
    echo "== branches (children first)"; "$bin" branches --n $N --ks $KS --ws $WS --order children > "$dir/branches.txt"
    echo "== branches (parent first)";   "$bin" branches --n $N --ks $KS --ws $WS --order parent > "$dir/branches-parent.txt"
    echo "== discard";   "$bin" discard --n $N --ws 10k,100k,1m --who dev  --reps 3 > "$dir/discard-dev.txt"
    "$bin" discard --n $N --ws 10k,100k,1m --who main --reps 3 > "$dir/discard-main.txt"
    date > "$dir/done"
    echo "done: python3 bench/profile/summarize_branch.py $dir" ;;
*) echo "unknown command $cmd" >&2; exit 2 ;;
esac
