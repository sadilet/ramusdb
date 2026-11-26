#!/bin/sh
# Index / Engine level harnesses (no server, no network): build, run, before/after, matrices.
#
#   index_bench.sh build <set|del|update> [--name NAME] [--src DIR]
#   index_bench.sh run   <set|del|update> [--name NAME] [harness args ...]
#   index_bench.sh ab    <set|del|update> <runs> <out-dir> [n ...]
#   index_bench.sh matrix <runs-libc> <runs-allocator-ablation> <out-dir>     (set only)
#   index_bench.sh move-matrix <out-dir>                                       (set only)
#
# build  compiles harness/<h>_profile.zig against the engine of this repository (or of another
#        checkout with --src, e.g. an older commit) into bench/build/profile/<h>_profile_<NAME>.
#        NAME defaults to `new`. The generated instrumented copies of trie_index.zig are made
#        from the same source tree, so every build is self-consistent.
# run    runs one binary and prints its report. Harness arguments:
#          set     timing <n> [libc|smp|fast] | counts | loop <n> <s> [alloc] | micro | move <n> [alloc]
#          del     [n]
#          update  counts | timing [n] | loop [n] [s] [smp|fast]
# ab     runs <runs> times, for each size (default 100000 and 1000000), the `base` and the `new`
#        binary one after the other, in alternating order, and writes
#        <out-dir>/index-<base|new>-<n>-run<k>.txt. Nothing else may be running.
#        Summarize with: python3 bench/profile/summarize_index.py <out-dir> base new
# matrix the SET investigation matrix (set_profile_new): timing with libc for n = 0 .. 1M,
#        then smp and fast for 100k and 1M, plus `micro` x3. Summarize with
#        summarize_index.py <out-dir> libc  (or smp, fast).
#
# Before/after of a change:
#   mkdir /tmp/ramus-base && git archive <commit> | tar -x -C /tmp/ramus-base
#   bench/profile/index_bench.sh build set --name base --src /tmp/ramus-base
#   bench/profile/index_bench.sh build set                    # the working tree, NAME=new
#   bench/profile/index_bench.sh ab set 5 bench/profile/results/set/my-run
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile

usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
[ $# -ge 1 ] || usage
cmd=$1; shift
h=set
case "$cmd" in build | run | ab) [ $# -ge 1 ] || usage; h=$1; shift ;; esac
case "$h" in set | del | update) ;; *) usage ;; esac

name=new src=.
while [ $# -gt 0 ]; do # options common to build and run; the rest is passed on
    case "$1" in
    --name) name=$2; shift 2 ;;
    --src) src=$2; shift 2 ;;
    *) break ;;
    esac
done
bin="$OUT/${h}_profile_$name"

build() {
    mkdir -p "$OUT"
    export RAMUS_SRC="$src" # read by the harness/make_*.py generators
    eng="$src/src/engine/engine.zig"
    echo "zig $(zig version), engine $src"
    case "$h" in
    set)
        python3 bench/profile/harness/make_instrumented_set.py
        python3 bench/profile/harness/make_experiment_move.py
        zig build-exe -OReleaseFast -fno-strip --dep engine --dep inst --dep mv \
            -Mroot=bench/profile/harness/set_profile.zig -Mengine="$eng" \
            -Minst="$OUT/trie_index_instrumented_set.zig" -Mmv="$OUT/trie_index_move_model.zig" \
            --name "set_profile_$name" -femit-bin="$bin" ;;
    update)
        python3 bench/profile/harness/make_instrumented.py
        zig build-exe -OReleaseFast -fno-strip --dep engine --dep inst \
            -Mroot=bench/profile/harness/update_profile.zig -Mengine="$eng" \
            -Minst="$OUT/trie_index_instrumented.zig" \
            --name "update_profile_$name" -femit-bin="$bin" ;;
    del)
        zig build-exe -OReleaseFast -fno-strip --dep engine \
            -Mroot=bench/profile/harness/del_profile.zig -Mengine="$eng" \
            --name "del_profile_$name" -femit-bin="$bin" ;;
    esac
    echo "built $bin"
}

exe() { [ -x "$OUT/${h}_profile_$1" ] || { echo "$OUT/${h}_profile_$1 missing: index_bench.sh build $h --name $1" >&2; exit 1; }; echo "$OUT/${h}_profile_$1"; }

harness_args() { # harness arguments of one timed run at size $1
    case "$h" in
    set) echo "timing $1 libc" ;;
    del) echo "$1" ;;
    update) echo "timing $1" ;;
    esac
}

case "$cmd" in
build) build ;;
run) exec "$(exe "$name")" "$@" ;;
ab)
    [ $# -ge 2 ] || usage
    runs=$1 dir=$2; shift 2
    sizes=${*:-"100000 1000000"}
    base=$(exe base); new=$(exe new)
    mkdir -p "$dir"
    k=1
    while [ "$k" -le "$runs" ]; do
        for n in $sizes; do
            if [ $((k % 2)) -eq 1 ]; then order="base new"; else order="new base"; fi
            for v in $order; do
                if [ "$v" = base ]; then b=$base; else b=$new; fi
                # shellcheck disable=SC2046
                "$b" $(harness_args "$n") > "$dir/index-$v-$n-run$k.txt"
            done
        done
        k=$((k + 1))
    done
    date > "$dir/index.done"
    echo "done: python3 bench/profile/summarize_index.py $dir base new" ;;
matrix) # as the SET investigation ran it
    [ $# -eq 3 ] || usage
    h=set; b=$(exe new); dir=$3
    mkdir -p "$dir"
    k=1
    while [ "$k" -le "$1" ]; do
        for n in 0 100 1000 10000 100000 1000000; do "$b" timing "$n" libc > "$dir/index-libc-$n-run$k.txt"; done
        k=$((k + 1))
    done
    k=1
    while [ "$k" -le "$2" ]; do
        for n in 100000 1000000; do
            for a in smp fast; do "$b" timing "$n" "$a" > "$dir/index-$a-$n-run$k.txt"; done
        done
        k=$((k + 1))
    done
    for k in 1 2 3; do "$b" micro > "$dir/micro-run$k.txt"; done
    date > "$dir/index.done" ;;
move-matrix) # the "move" model experiment of the SET investigation
    [ $# -eq 1 ] || usage
    h=set; b=$(exe new); dir=$1
    mkdir -p "$dir"
    k=1
    while [ "$k" -le 5 ]; do
        for n in 1000 10000 100000 1000000; do "$b" move "$n" libc > "$dir/move-libc-$n-run$k.txt"; done
        k=$((k + 1))
    done
    k=1
    while [ "$k" -le 3 ]; do
        for n in 100000 1000000; do "$b" move "$n" fast > "$dir/move-fast-$n-run$k.txt"; done
        k=$((k + 1))
    done
    date > "$dir/move.done" ;;
*) usage ;;
esac
