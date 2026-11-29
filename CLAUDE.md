# Project Instructions

## Zig Version and Documentation

- Always run `zig version` before writing Zig code.
- Use the official Zig documentation corresponding to the installed version.
- Official documentation: https://ziglang.org/documentation/
- Do not assume compatibility with older or newer Zig versions.
- Verify standard library APIs and build system APIs against the
 documentation for the installed version.
- If documentation is unclear, inspect compiler examples or source.
- Never invent Zig APIs.
- Prefer simple, idiomatic code compatible with the installed compiler.

## Limitations Register

- `LIMITATIONS.md` is the single register of known limitations, bugs,
  workarounds and assumptions. It is written in English.
- At the end of every phase (and whenever a new limitation is discovered),
  update it: add new entries with the next free `L<n>` id, change the status of
  existing ones, and append to the per-phase log at the bottom.
- Never delete an entry; close it with status `закрыто` and a pointer to the fix.
- The end-of-phase summary must list new and changed entries.

## Graphify

Graphify is available for architectural exploration and code navigation.

Use Graphify when tasks involve:
- understanding architecture or subsystem boundaries
- tracing callers, dependencies or execution paths
- assessing the impact of code changes
- investigating ownership, refcount, COW or branch lifecycle
- identifying relevant tests for a change

For structural investigations, use Graphify before broad manual searches.
Treat the graph as a navigation aid, not as ground truth.
Always verify conclusions against the actual source code.

Do not use Graphify for trivial isolated changes where it adds no value.
