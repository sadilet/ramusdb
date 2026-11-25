# Vendored: libhamt

> **Status: not built, not used.** RamusDB's index is now a Zig-native reference-counted
> HAMT (`src/engine/trie_index.zig`). This directory and `legacy/libhamt-adapter/` are
> kept for reference only (see L37 in `LIMITATIONS.md`) and can be deleted.

- Upstream: https://github.com/mkirchner/hamt
- Commit: `100ec3e` ("Add a table cache (#43)"), 2024-02-10
- License: MIT (see `LICENSE`)

## Files

| Here | Upstream | Status |
|---|---|---|
| `include/hamt.h` | `include/hamt.h` | unmodified |
| `src/internal_types.h` | `src/internal_types.h` | unmodified |
| `LICENSE` | `LICENSE` | unmodified |
| `src/hamt.c` | `src/hamt.c` | **patched**, see below |

Intentionally omitted: the table cache (`cache.c`, `WITH_TABLE_CACHE`; it is
inconsistent with `hamt_delete`), `murmur3.c` / `uh.c` (hashing is done in Zig),
tests, benchmarks and docs.

## Patches

Each patch is a unified diff in `patches/` against the upstream commit above. The
vendored `src/hamt.c` is exactly upstream plus these patches, applied in order:

    patch -p1 < patches/0001-unsigned-bitmask.patch   # run in a directory with src/hamt.c

### 0001-unsigned-bitmask

libhamt builds its 32-bit bitmaps with the signed literal `1` (`1 << index`,
`(1 << sparse_index) - 1`, ...) with `index` up to 31. In C, `1 << 31` on an `int`
and the overflow in `(1 << 31) - 1` are undefined behavior, and Zig's default Debug
UBSan aborts on them. The bitmaps are `uint32_t`, so the intent is unambiguous: the
patch changes the seven literals to `1u` (and the `- 1` to `- 1u`). It changes no
behavior, only removes the undefined behavior. Lines touched in `hamt.c`:
123, 130, 173, 191, 269, 308, 318 (upstream numbering).

With this patch no compiler flag or sanitizer exception is needed
(the former `build.zig` passed only `-std=c11`). When updating upstream, re-apply the patch and
check whether upstream fixed the issue itself.

Known upstream problems that are NOT patched (they are mitigated in the adapter or
accepted) are listed in the top-level `LIMITATIONS.md`.
