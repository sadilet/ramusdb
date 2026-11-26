#!/bin/sh
# Builds the UPDATE investigation harness (no change to src/ or build.zig) and runs a mode.
#   bench/profile/run.sh build
#   bench/profile/run.sh counts | timing [n] | loop [n] [seconds] [smp|fast]
set -eu
cd "$(dirname "$0")/../.."
OUT=bench/build/profile
BIN=$OUT/update_profile
mkdir -p "$OUT"
if [ "${1:-}" = build ] || [ ! -x "$BIN" ]; then
    python3 bench/profile/make_instrumented.py
    zig version
    zig build-exe -OReleaseFast -fno-strip \
        --dep engine --dep inst -Mroot=bench/profile/update_profile.zig \
        -Mengine=src/engine/engine.zig \
        -Minst="$OUT/trie_index_instrumented.zig" \
        --name update_profile -femit-bin="$BIN"
    rm -f "$OUT"/update_profile.o
    [ "${1:-}" = build ] && exit 0
fi
exec "$BIN" "$@"
