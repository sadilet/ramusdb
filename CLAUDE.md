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
- Never delete an entry; close it with status `closed` and a pointer to the fix.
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

## Session Handoff

- `HANDOFF.md` in the repository root is the compact, up-to-date context for a
  fresh Claude Code session.
- At the start of a fresh session, read `CLAUDE.md` and `HANDOFF.md` first, then
  verify the relevant details against the repository.
- Update it at the end of every substantial implementation task, research phase
  or meaningful milestone; not after trivial tasks.
- Keep it concise, ideally under 150 lines. It is a snapshot, not a log: update
  existing content instead of accumulating history.
- Cover the current project state, completed work, relevant commits, important
  decisions, known limitations and the next agreed task, if any.
- Link to detailed documentation, reports and benchmarks instead of duplicating
  them.
- Distinguish verified facts from hypotheses and unresolved issues.
- Verify repository state (git log, files) rather than relying only on
  conversation history.
- Do not invent a next task; record one only if it was agreed.
- At the end of a substantial task, say whether `HANDOFF.md` was updated.
