const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // libhamt (vendored C library). Only the adapter touches these declarations,
    // via `@import("hamt_c")`.
    const hamt_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/hamt/include/hamt.h"),
        .target = target,
        .optimize = optimize,
    });
    hamt_c.addIncludePath(b.path("vendor/hamt/include"));

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "hamt_c", .module = hamt_c.createModule() },
        },
    });
    root_module.addIncludePath(b.path("vendor/hamt/include"));
    root_module.addCSourceFiles(.{
        .root = b.path("vendor/hamt/src"),
        .files = &.{"hamt.c"},
        // libhamt builds bitmasks with signed ints: `1 << index` and
        // `(1 << index) - 1` with index up to 31. Both are undefined behavior in C
        // (and trap under Zig's default Debug UBSan) but it does mean the intended
        // 32-bit pattern. -fwrapv makes the overflow defined wraparound and
        // -fno-sanitize=shift silences the shift check; all other sanitizers stay on.
        // See vendor/hamt/VENDORED.md.
        .flags = &.{ "-std=c11", "-fwrapv", "-fno-sanitize=shift" },
    });

    const exe = b.addExecutable(.{
        .name = "ramusdb",
        .root_module = root_module,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the RamusDB demo");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // All tests are reachable from src/main.zig (see its `test` block).
    const unit_tests = b.addTest(.{ .root_module = root_module });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);
}
