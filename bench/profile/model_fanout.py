#!/usr/bin/env python3
"""Model (NOT an implementation): what a path-copying write would have to copy in a hash trie with
2^b-way tables over N random 64-bit hashes, counting only occupied slots (compact HAMT, 8-byte
slots, 8-byte header). For a uniformly random existing key: tables on its path (= read depth =
tables rebuilt by a COW write), slots copied (= sibling refcounts touched by copyRetain), and bytes
of table allocated.   usage: model_fanout.py [N]"""
import random
import sys

N = int(sys.argv[1]) if len(sys.argv) > 1 else 1_000_000
random.seed(1)
hashes = [random.getrandbits(64) for _ in range(N)]

print(f"N={N}\n\n| fan-out | tables on path | slots copied | table bytes copied | read: tables walked |\n|---|---|---|---|---|")
for b in (2, 3, 4, 5, 6):
    mask = (1 << b) - 1
    depth_sum = slot_sum = byte_sum = 0
    stack = [(hashes, 0)]
    while stack:
        keys, shift = stack.pop()
        groups = {}
        for h in keys:
            groups.setdefault((h >> shift) & mask, []).append(h)
        s = len(groups)
        m = len(keys)
        depth_sum += m
        slot_sum += s * m
        byte_sum += (8 + 8 * s) * m
        for g in groups.values():
            if len(g) > 1:
                stack.append((g, shift + b))
    print(f"| {1 << b} | {depth_sum / N:.2f} | {slot_sum / N:.1f} | {byte_sum / N:.0f} | {depth_sum / N:.2f} |")
