const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_module = createModule(b, "src/main.zig", target, optimize);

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

    // The network server (RESP2). `zig build server -- --port 6380`. The test suite
    // reaches the server code through src/main.zig; this only builds the executable.
    const server_exe = b.addExecutable(.{
        .name = "ramusdb-server",
        .root_module = createModule(b, "src/server_main.zig", target, optimize),
    });
    b.installArtifact(server_exe);
    const server_step = b.step("server", "Run the RamusDB server (arguments after --)");
    const server_cmd = b.addRunArtifact(server_exe);
    server_step.dependOn(&server_cmd.step);
    server_cmd.step.dependOn(b.getInstallStep());
    server_cmd.addPassthruArgs();

    // Memory usage report. Not installed; run with `zig build memreport`.
    const memreport = b.addExecutable(.{
        .name = "memreport",
        .root_module = createModule(b, "src/memreport.zig", target, optimize),
    });
    const memreport_step = b.step("memreport", "Print memory usage and sharing measurements");
    memreport_step.dependOn(&b.addRunArtifact(memreport).step);

    // Time and real-memory benchmark. Run with `zig build bench -Doptimize=ReleaseFast`:
    // timings from Debug builds mean nothing.
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = createModule(b, "src/bench.zig", target, optimize),
    });
    const bench_step = b.step("bench", "Run the time and memory benchmark");
    bench_step.dependOn(&b.addRunArtifact(bench).step);

    // Ownership verification (src/tests/ownership_test.zig) is configured here: tier,
    // seed and size are compiled in as the `verify_options` module (see docs/TESTING.md).
    const verify_options = b.addOptions();
    verify_options.addOption(VerifyTier, "tier", b.option(
        VerifyTier,
        "tier",
        "Ownership verification tier: quick (default), regular or stress",
    ) orelse .quick);
    verify_options.addOption(?u64, "seed", b.option(
        u64,
        "seed",
        "Ownership verification: run only this seed (a failure prints the seed to use)",
    ));
    verify_options.addOption(?usize, "ops", b.option(
        usize,
        "ops",
        "Ownership verification: operations per run (overrides the tier)",
    ));
    verify_options.addOption(?usize, "check-every", b.option(
        usize,
        "check-every",
        "Ownership verification: full check every N operations (1 pinpoints a failing step)",
    ));
    verify_options.addOption(bool, "fuzz-log", b.option(
        bool,
        "fuzz-log",
        "Ownership verification: print one summary line per run",
    ) orelse false);

    // All tests are reachable from src/main.zig (see its `test` block). The test module
    // is separate from the executables' so that changing verification options does not
    // rebuild them.
    const test_module = createModule(b, "src/main.zig", target, optimize);
    test_module.addOptions("verify_options", verify_options);
    const unit_tests = b.addTest(.{ .root_module = test_module });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);

    // Only the ownership verification, for the heavier tiers:
    // `zig build test-ownership -Dtier=regular`.
    const ownership_module = createModule(b, "src/ownership_tests.zig", target, optimize);
    ownership_module.addOptions("verify_options", verify_options);
    const ownership_tests = b.addTest(.{ .root_module = ownership_module });
    const run_ownership_tests = b.addRunArtifact(ownership_tests);
    const ownership_step = b.step("test-ownership", "Run only the ownership verification tests (see -Dtier)");
    ownership_step.dependOn(&run_ownership_tests.step);
}

const VerifyTier = enum { quick, regular, stress };

fn createModule(
    b: *std.Build,
    root_source_file: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root_source_file),
        .target = target,
        .optimize = optimize,
    });
}
