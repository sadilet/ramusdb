//! Index abstraction used by the engine.
//!
//! An index maps byte-string keys to byte-string values and is *persistent*: every
//! modification takes a `Root` and returns a new `Root`; old roots stay valid and
//! readable, and versions share unchanged structure.
//!
//! Contract (what the engine may rely on):
//!   create(gpa) !*Index          deinit()
//!   emptyRoot() Root             (owned reference)
//!   get(root, key) ?[]const u8
//!   set(root, key, value) !Root  (owned reference; copies key and value; always path-copies)
//!   tryUpdateInPlace(root, key, value) !InPlaceResult
//!       Consuming-style update for a uniquely owned path (see trie_index.zig). `set`
//!       itself stays purely persistent so a borrowed input root remains an unchanged
//!       snapshot.
//!   trySetInPlace(*root, key, value) !SetInPlaceResult
//!       Consuming write for a uniquely owned path (see trie_index.zig): replaces an
//!       existing key (.updated) or adds a new one (.inserted) in a single walk, and
//!       updates the caller's `Root`. `tryInsertInPlace` is the insert-only variant
//!       (.exists for a present key).
//!   setConsuming(*root, key, value) !SetInPlaceResult
//!       The engine's SET: like `trySetInPlace` but never `.ineligible`. Exclusively
//!       owned tables on the walked path are changed in place; the first shared table
//!       and everything below it is path-copied (see trie_index.zig). Updates the
//!       caller's `Root`; the caller keeps its one reference. On OutOfMemory nothing
//!       changes.
//!   delete(root, key) !Root      (owned reference; the same version if key is absent)
//!   tryDeleteInPlace(*root, key) !DeleteInPlaceResult
//!       Consuming removal for a uniquely owned path (see trie_index.zig); it updates
//!       the caller's `Root` in place, or reports `.ineligible`. `delete` itself stays
//!       purely persistent.
//!   deleteConsuming(*root, key) !DeleteInPlaceResult
//!       The engine's DEL: like `tryDeleteInPlace` but never `.ineligible`. Exclusively
//!       owned tables on the walked path are changed in place; the first shared table and
//!       everything below it is path-copied (see trie_index.zig). Updates the caller's
//!       `Root`; the caller keeps its one reference. On OutOfMemory nothing changes.
//!   len(root) usize
//!   retain(root)                 release(root)
//!
//! Root ownership: `emptyRoot`, `set` and `delete` return a root the caller owns
//! (one reference). Input roots are only borrowed, never consumed. A new owner of an
//! existing root (e.g. a new branch) calls `retain`; every owner calls `release`
//! exactly once when it stops using its root. After `release` the owner must not use
//! that root again. `release` really frees: everything no other version shares is
//! returned to the allocator at once. A slice returned by `get` is valid only while
//! the root it was read from is still held.
//!
//! Errors: `set` and `delete` return `error.OutOfMemory` when an allocation fails; the
//! input root is unchanged and nothing leaks.
//!
//! The implementation is selected here; engine code must not import it directly.

pub const Index = @import("trie_index.zig");
pub const Root = Index.Root;
