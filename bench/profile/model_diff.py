#!/usr/bin/env python3
"""MODEL, not an implementation and not a benchmark.

Canonical 32-way compact HAMT over N random 64-bit hashes (the shape `trie_index.zig` builds:
an entry sits as high as possible; a non-root table exists at a 5L-bit hash prefix iff >= 2 keys
share that prefix). For k distinct keys written on one branch after a fork, a pointer-skipping
DIFF must descend exactly the tables on those keys' root-to-leaf paths (everything else is
pointer-equal) and compare every slot of each such table. Counts:
  pairs   = distinct table pairs visited (union of paths)
  slots   = slot comparisons (occupied slots of the visited tables, one side)
  entries = entries whose slot raw differs (= written keys, per side)
Compared with an aligned full walk (no pointer skipping): all tables, all slots, all entries.
Read volume (both sides; table = 8 B header + 8 B per slot, entry = 12 B header + 16 B key + 64 B value
= 92 B as in COW_REPORT.md): objects = 2 x pairs + 2 x entries; full walk = every table and entry of
both trees. Ratios are of modelled work, not of time.
usage: model_diff.py [N] [seed]
"""
import random
import sys
from collections import Counter

N = int(sys.argv[1]) if len(sys.argv) > 1 else 1_000_000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
rng = random.Random(seed)
hashes = [rng.getrandbits(64) for _ in range(N)]

MAXL = 13
mask = [(1 << (5 * L)) - 1 if 5 * L < 64 else (1 << 64) - 1 for L in range(MAXL + 1)]

counts = []  # counts[L][prefix] = keys under that 5L-bit prefix
for L in range(MAXL + 1):
    c = Counter(h & mask[L] for h in hashes)
    counts.append(c)
    if L > 0 and max(c.values()) < 2:
        break
levels = len(counts)


def table_exists(L, p):
    return L == 0 or counts[L].get(p, 0) >= 2


# slots[L][p] = occupied slots of the table at (L, p) = distinct child prefixes.
slots = [Counter() for _ in range(levels)]
for L in range(levels - 1):
    for q in counts[L + 1]:
        p = q & mask[L]
        if table_exists(L, p):
            slots[L][p] += 1

tables_per_level = [sum(1 for p in counts[L] if table_exists(L, p) and slots[L][p] > 0) for L in range(levels)]
total_tables = sum(tables_per_level)
total_slots = sum(sum(s.values()) for s in slots)

print(f"N={N} seed={seed}")
print("tables per level:", tables_per_level, "total", total_tables, "total slots", total_slots)


def path(h):
    out = []
    for L in range(levels):
        p = h & mask[L]
        if table_exists(L, p) and slots[L][p] > 0:
            out.append((L, p))
        else:
            break
    return out


plen = [len(path(h)) for h in rng.sample(hashes, 20000)]
print(f"mean tables on a path: {sum(plen)/len(plen):.3f}")

ENTRY = 92
full_objects = 2 * (total_tables + N)
full_bytes = 2 * (8 * total_tables + 8 * total_slots + ENTRY * N)
print(f"aligned full walk (no pointer skipping), both sides: {full_objects:,} objects, {full_bytes/1e6:.1f} MB")
print("\n| k distinct written | pairs visited | % of tables | slot compares | % of slots | slots per key | objects read | MB read | full walk / this (objects) | (bytes) |")
print("|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
for k in (10, 100, 1_000, 10_000, 100_000, 300_000, 1_000_000):
    if k > N:
        break
    chosen = rng.sample(hashes, k)
    seen = set()
    for h in chosen:
        seen.update(path(h))
    sc = sum(slots[L][p] for (L, p) in seen)
    objs = 2 * len(seen) + 2 * k
    byts = 2 * (8 * len(seen) + 8 * sc) + 2 * ENTRY * k
    print(f"| {k:,} | {len(seen):,} | {100*len(seen)/total_tables:.1f}% | {sc:,} | {100*sc/total_slots:.1f}% | {sc/k:.1f} | {objs:,} | {byts/1e6:.2f} | {full_objects/objs:,.1f}x | {full_bytes/byts:,.1f}x |")
