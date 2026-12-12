//! Build script for Zite.
//!
//! Steps:
//!   zig build        builds the static library into zig-out/lib
//!   zig build test   runs every unit test reachable from src/root.zig
//!
//! Later milestones add build options here for selecting modules
//! (storage engines, type packs, SQLite compatibility); see docs/plan.md.

const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // build.zig.zon is the single source of truth for the version.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);

    const zite_module = b.addModule("zite", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    zite_module.addOptions("build_options", build_options);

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
}
