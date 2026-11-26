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
//!       Consuming-style update for a uniquely owned path (see trie_index.zig). The
//!       engine uses this before `set` for existing-key writes; `set` itself stays
//!       purely persistent so a borrowed input root remains an unchanged snapshot.
//!   delete(root, key) !Root      (owned reference; the same version if key is absent)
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
