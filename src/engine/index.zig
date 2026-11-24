//! Index abstraction used by the engine.
//!
//! An index maps byte-string keys to byte-string values and is *persistent*: every
//! modification takes a `Root` and returns a new `Root`; old roots stay valid and
//! readable, and versions share unchanged structure.
//!
//! Contract (what the engine may rely on):
//!   create(gpa) !*Index          deinit()
//!   emptyRoot() Root
//!   get(root, key) ?[]const u8   (slice valid until deinit)
//!   set(root, key, value) !Root  (copies key and value)
//!   delete(root, key) Root       (same root if the key is absent)
//!   len(root) usize
//!
//! The implementation is selected here; engine code must not import it directly.

pub const Index = @import("hamt_adapter.zig");
pub const Root = Index.Root;
