#!/bin/sh
# COW write-cost investigation (Phase 6.3).
#
#   cow_bench.sh build [--src DIR]        generate the experiment copies and compile the harness
#   cow_bench.sh run <mode> [options]     one mode: selftest | counts | time | bykt   (run with no mode for help)
#   cow_bench.sh all <out-dir>            the whole suite that COW_REPORT.md reports (about 5 minutes)
#
# build  runs harness/make_experiment_cow.py (writes bench/build/profile/trie_index_cow_count.zig and
#        ..._cow_time.zig from src/engine/trie_index.zig; production is never modified) and compiles
#        harness/cow_profile.zig with ReleaseFast against three modules: the unmodified engine, the
#        counting copy and the timing copy. See the header of cow_profile.zig.
# all    selftest -> counts (update, insert) -> time (update, insert, smp allocator, 1M-write run)
#        -> bykt, then the summaries:
#            python3 bench/profile/summarize_cow.py <out-dir>/time.txt
#            python3 bench/profile/fit_cow_cost.py  <out-dir>/counts.txt <out-dir>/time.txt
#            python3 bench/profile/model_fanout.py
#
# The machine must be otherwise idle (laptop on AC power); see LIMITATIONS.md L55, L81, L82-L86.
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile
bin="$OUT/cow_profile"

[ $# -ge 1 ] || { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
cmd=$1; shift
src=.
if [ "${1:-}" = "--src" ]; then src=$2; shift 2; fi

case "$cmd" in
build)
    mkdir -p "$OUT"
    echo "zig $(zig version), engine $src"
    RAMUS_SRC="$src" python3 bench/profile/harness/make_experiment_cow.py
    zig build-exe -OReleaseFast -fno-strip --dep engine --dep cnt --dep tim \
        -Mroot=bench/profile/harness/cow_profile.zig -Mengine="$src/src/engine/engine.zig" \
        -Mcnt="$OUT/trie_index_cow_count.zig" -Mtim="$OUT/trie_index_cow_time.zig" \
        -lc --name cow_profile -femit-bin="$bin"
    echo "built $bin" ;;
run)
    [ -x "$bin" ] || { echo "$bin missing: cow_bench.sh build" >&2; exit 1; }
    exec "$bin" "$@" ;;
all)
    [ $# -ge 1 ] || { echo "usage: cow_bench.sh all <out-dir>" >&2; exit 2; }
    dir=$1
    [ -x "$bin" ] || { echo "$bin missing: cow_bench.sh build" >&2; exit 1; }
    mkdir -p "$dir"
    { date; zig version; uname -a; pmset -g batt 2>/dev/null | head -1; } > "$dir/env.txt"
    echo "== selftest";  "$bin" selftest --ops 200k > "$dir/selftest.txt"; cat "$dir/selftest.txt"
    echo "== counts";    "$bin" counts --n 1m --stages 0,1k,10k,100k,300k,1m > "$dir/counts.txt"
    "$bin" counts --n 1m --op insert --stages 0,100k > "$dir/counts_insert.txt"
    echo "== time";      "$bin" time --n 1m --stages 0,1k,10k,100k,300k,1m --reps 5 > "$dir/time.txt"
    "$bin" time --n 1m --op insert --stages 0,10k,100k,300k --variants solo,prod,base,suffix --reps 3 > "$dir/time_insert.txt"
    "$bin" time --n 1m --stages 0,10k,100k,1m --dists uniform --variants solo,base,suffix --reps 3 --alloc smp > "$dir/time_smp.txt"
    "$bin" time --n 1m --stages 0 --m 1m --variants solo,base,suffix --reps 3 > "$dir/time_full1m.txt"
    echo "== bykt";      "$bin" bykt --n 1m --stages 0,10k,100k,1m --dists uniform --m 20000 --reps 3 > "$dir/bykt.txt"
    date > "$dir/done"
    echo "done" ;;
*) echo "unknown command $cmd" >&2; exit 2 ;;
esac
