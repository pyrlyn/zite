//! Zite: a modular embedded database engine.
//!
//! This is the library root. M0 only exposes version information; the
//! core, storage engines, module system and driver arrive in later
//! milestones (see docs/plan.md).

const std = @import("std");
const build_options = @import("build_options");

/// Version string of the Zite library, taken from build.zig.zon.
pub const version_string: []const u8 = build_options.version;

/// Parsed semantic version of the Zite library.
pub const version: std.SemanticVersion = std.SemanticVersion.parse(version_string) catch
    @compileError("build.zig.zon version is not a valid semantic version");

test "version string round-trips through the semantic version" {
    var buffer: [std.fmt.count("{f}", .{version})]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&buffer, "{f}", .{version});
    try std.testing.expectEqualStrings(version_string, formatted);
}
