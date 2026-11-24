# Vendored: libhamt

- Upstream: https://github.com/mkirchner/hamt
- Commit: `100ec3e` ("Add a table cache (#43)"), 2024-02-10
- License: MIT (see `LICENSE`)

Files are **unmodified** copies of upstream:

| Here | Upstream |
|---|---|
| `include/hamt.h` | `include/hamt.h` |
| `src/hamt.c` | `src/hamt.c` |
| `src/internal_types.h` | `src/internal_types.h` |
| `LICENSE` | `LICENSE` |

Intentionally omitted: the table cache (`cache.c`, `WITH_TABLE_CACHE`; it is
inconsistent with `hamt_delete`), `murmur3.c` / `uh.c` (hashing is done in Zig),
tests, benchmarks and docs.

## Build flags (see `build.zig`)

`-std=c11 -fwrapv -fno-sanitize=shift`. libhamt builds bitmasks with signed ints
(`1 << index`, `(1 << index) - 1`, index up to 31): undefined behavior in C that
Zig's default Debug UBSan traps on, but which means the intended 32-bit pattern.
`-fwrapv` defines the overflow as wraparound and `-fno-sanitize=shift` silences the
shift check; every other sanitizer stays enabled.

Known upstream problems are documented in the top-level README. Do not edit these
files in place; if a patch becomes necessary, record it here.
