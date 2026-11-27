//! Test root for `zig build test-ownership`: only the ownership verification, so the
//! heavier tiers do not also run the other ~130 tests. The same files are part of
//! `zig build test` through `main.zig`.

test {
    _ = @import("tests/verify_digest_test.zig");
    _ = @import("tests/ownership_test.zig");
}
