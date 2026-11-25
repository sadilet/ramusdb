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

    // All tests are reachable from src/main.zig (see its `test` block).
    const unit_tests = b.addTest(.{ .root_module = root_module });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);
}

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
