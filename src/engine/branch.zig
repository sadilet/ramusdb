//! A branch is lightweight metadata: a name and a reference to one complete version
//! of the index. It holds no data of its own, never traverses the index and knows
//! nothing about the index internals.

const Root = @import("index.zig").Root;

pub const Branch = struct {
    /// Owned by the engine; the same allocation is used as the branch table key.
    name: []const u8,
    /// The branch owns exactly one reference to this root (see `index.zig`).
    root: Root,
};
