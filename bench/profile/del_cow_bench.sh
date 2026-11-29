#!/bin/sh
# Shared-path DEL investigation (Phase 6.4).
#
#   del_cow_bench.sh build [--src DIR] [--copies DIR] [--name NAME]
#                                            generate the experiment copies and compile the harness
#   del_cow_bench.sh run <mode> [options]    one mode: selftest | counts | time | bykt   (no mode: help)
#   del_cow_bench.sh all <out-dir>           the suite DEL_COW_REPORT.md reports
#
# build  runs harness/make_experiment_del.py (writes bench/build/profile/trie_index_del_count.zig and
#        ..._del_time.zig from src/engine/trie_index.zig; production is never modified) and compiles
#        harness/del_cow_profile.zig with ReleaseFast against three modules: the unmodified engine, the
#        counting copy and the timing copy. See the header of del_cow_profile.zig.
#        --src DIR      the checkout whose Engine is linked (arms prod, prod_solo); default: this one
#        --copies DIR   the checkout the copies are generated from (default: --src). Since Phase 6.4b the
#                       working tree's trie_index.zig no longer has the anchors of the experiment, so a
#                       binary for the integrated engine is built with --copies <pre-6.4b checkout>.
#        --name NAME    binary bench/build/profile/del_cow_profile_NAME (default: del_cow_profile)
# Before/after of Engine.del: build one binary per engine (same --copies), run the prod / prod_solo arms of both.
# Summaries: python3 bench/profile/summarize_del_cow.py <out-dir>
#
# The machine must be otherwise idle (laptop on AC power); see LIMITATIONS.md L55, L81, L85.
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile
bin="$OUT/del_cow_profile"

[ $# -ge 1 ] || { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
cmd=$1; shift
src=. copies= name=
while [ $# -gt 0 ]; do
    case "$1" in
    --src) src=$2; shift 2 ;;
    --copies) copies=$2; shift 2 ;;
    --name) name=_$2; shift 2 ;;
    *) break ;;
    esac
done
copies=${copies:-$src}
bin="$OUT/del_cow_profile$name"

case "$cmd" in
build)
    mkdir -p "$OUT"
    echo "zig $(zig version), engine $src, copies from $copies"
    RAMUS_SRC="$copies" python3 bench/profile/harness/make_experiment_del.py
    zig build-exe -OReleaseFast -fno-strip --dep engine --dep cnt --dep tim \
        -Mroot=bench/profile/harness/del_cow_profile.zig -Mengine="$src/src/engine/engine.zig" \
        -Mcnt="$OUT/trie_index_del_count.zig" -Mtim="$OUT/trie_index_del_time.zig" \
        -lc --name "del_cow_profile$name" -femit-bin="$bin"
    echo "built $bin" ;;
run)
    [ -x "$bin" ] || { echo "$bin missing: del_cow_bench.sh build" >&2; exit 1; }
    exec "$bin" "$@" ;;
all)
    [ $# -ge 1 ] || { echo "usage: del_cow_bench.sh all <out-dir>" >&2; exit 2; }
    dir=$1
    [ -x "$bin" ] || { echo "$bin missing: del_cow_bench.sh build" >&2; exit 1; }
    mkdir -p "$dir"
    { date; zig version; uname -a; pmset -g batt 2>/dev/null | head -1; } > "$dir/env.txt"
    st="0,1k,10k,100k,300k,1m"
    echo "== selftest"; "$bin" selftest --ops 100k > "$dir/selftest.txt"; cat "$dir/selftest.txt"
    echo "== counts";   "$bin" counts --n 1m --stages $st > "$dir/counts.txt"
    "$bin" counts --n 1m --warm del --stages 0,10k,100k,300k --dists uniform > "$dir/counts_wdel.txt"
    "$bin" counts --n 1m --op miss --stages 0,10k,100k,1m --dists uniform > "$dir/counts_miss.txt"
    "$bin" counts --n 100k --stages 0,1k,10k,100k --dists uniform > "$dir/counts_100k.txt"
    "$bin" counts --n 1m --stages 0 --m 1m --dists uniform > "$dir/counts_drain1m.txt"
    echo "== time";     "$bin" time --n 1m --stages $st --reps 5 > "$dir/time.txt"
    "$bin" time --n 1m --warm del --stages 0,10k,100k,300k --dists uniform --reps 5 > "$dir/time_wdel.txt"
    "$bin" time --n 1m --op miss --stages 0,10k,100k,1m --dists uniform --reps 5 > "$dir/time_miss.txt"
    "$bin" time --n 100k --stages 0,1k,10k,100k --reps 5 > "$dir/time_100k.txt"
    "$bin" time --n 1m --stages 0 --m 100k --dists uniform --reps 3 > "$dir/time_batch100k.txt"
    "$bin" time --n 1m --stages 0 --m 1m --dists uniform --variants solo,prod,base,suffix --reps 3 > "$dir/time_drain1m.txt"
    echo "== bykt";     "$bin" bykt --n 1m --stages 0,10k,100k,1m --dists uniform --m 20000 --reps 3 > "$dir/bykt.txt"
    date > "$dir/done"
    echo "done" ;;
*) echo "unknown command $cmd" >&2; exit 2 ;;
esac
