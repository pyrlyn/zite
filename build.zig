//! Build script for Zite.
//!
//! Steps:
//!   zig build        builds the static library into zig-out/lib
//!   zig build test   runs every unit test reachable from src/root.zig
//!   zig build coverage  runs them and reports which lines ran
//!
//! Later milestones add build options here for selecting modules
//! (storage engines, type packs, SQLite compatibility); see docs/plan.md.

const std = @import("std");
const manifest = @import("build.zig.zon");

/// `zig build coverage` fails below this. From the v0.1 exit criteria in
/// docs/plan.md.
const coverage_minimum_percent = 85;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // build.zig.zon is the single source of truth for the version.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);
    const lmdb_enabled = b.option(bool, "lmdb", "Compile in the LMDB Engine (default: true)") orelse true;
    const default_engine = b.option([]const u8, "default-engine", "Storage engine used when the config names none: lmdb or zid (default: lmdb, or zid with -Dlmdb=false)") orelse
        (if (lmdb_enabled) "lmdb" else "zid");
    build_options.addOption(bool, "lmdb", lmdb_enabled);
    build_options.addOption([]const u8, "default_engine", default_engine);

    const zite_module = b.addModule("zite", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    zite_module.addOptions("build_options", build_options);
    if (lmdb_enabled) {
        if (b.lazyDependency("lmdb", .{})) |lmdb| {
            const lmdb_dir = lmdb.path("libraries/liblmdb");
            zite_module.link_libc = true;
            zite_module.addIncludePath(lmdb_dir);
            zite_module.addCSourceFiles(.{
                .root = lmdb_dir,
                .files = &.{ "mdb.c", "midl.c" },
                .flags = &.{ "-pthread", "-W", "-Wall", "-Wno-unused-parameter", "-Wno-format-extra-args" },
            });
        }
    }

    const lib = b.addLibrary(.{
        .name = "zite",
        .linkage = .static,
        .root_module = zite_module,
    });
    b.installArtifact(lib);

    const unit_tests = b.addTest(.{ .root_module = zite_module });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // Line coverage of the unit tests (see tools/coverage/test_runner.zig).
    const coverage_step = b.step("coverage", "Report line coverage of the unit tests in zig-out/coverage (x86-64 Linux)");
    if (target.result.os.tag == .linux and target.result.cpu.arch == .x86_64) {
        const coverage_tests = b.addTest(.{
            .name = "coverage",
            .root_module = zite_module,
            .test_runner = .{ .path = b.path("tools/coverage/test_runner.zig"), .mode = .simple },
            .use_llvm = true,
        });
        const run_coverage = b.addRunArtifact(coverage_tests);
        run_coverage.setCwd(b.path("."));
        run_coverage.addArg(b.fmt("{d}", .{coverage_minimum_percent}));
        for ([_][]const u8{ "summary.md", "lcov.info" }) |name| {
            const install = b.addInstallFile(run_coverage.addOutputFileArg(name), b.fmt("coverage/{s}", .{name}));
            coverage_step.dependOn(&install.step);
        }
    } else {
        coverage_step.dependOn(&b.addFail("coverage needs an x86-64 Linux target").step);
    }

    // Storage engine benchmark (always optimized; see bench/README.md).
    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench/storage_bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench_zite = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_zite.addOptions("build_options", build_options);
    if (lmdb_enabled) {
        if (b.lazyDependency("lmdb", .{})) |lmdb| {
            const lmdb_dir = lmdb.path("libraries/liblmdb");
            bench_zite.link_libc = true;
            bench_zite.addCSourceFiles(.{
                .root = lmdb_dir,
                .files = &.{ "mdb.c", "midl.c" },
                .flags = &.{ "-O2", "-pthread", "-Wno-unused-parameter" },
            });
        }
    }
    bench_module.addImport("zite", bench_zite);
    const bench_exe = b.addExecutable(.{ .name = "zite-storage-bench", .root_module = bench_module });
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    const bench_step = b.step("bench", "Build the storage engine benchmark into zig-out/bin");
    bench_step.dependOn(&install_bench.step);
}
