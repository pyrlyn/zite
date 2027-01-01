//! Zite: a modular embedded database engine.
//!
//! This is the library root. So far it exposes the virtual file layer and
//! the pager; the core, storage engines, module system and driver arrive in
//! later milestones (see docs/plan.md).

const std = @import("std");
const build_options = @import("build_options");

/// Virtual file layer: real files and an in-memory file for crash tests.
pub const vfs = @import("os/vfs.zig");

/// Page format, page cache and pager.
pub const pager = struct {
    pub const format = @import("pager/format.zig");
    pub const cache = @import("pager/cache.zig");
    pub const wal = @import("pager/wal.zig");
    pub const Pager = @import("pager/pager.zig").Pager;
    pub const Page = @import("pager/pager.zig").Page;
    pub const Options = @import("pager/pager.zig").Options;
    pub const Error = @import("pager/pager.zig").Error;
};

/// Storage layer: one key-value interface over the LMDB Engine and the
/// ZID Engine. See docs/storage.md.
pub const storage = @import("storage/api.zig");

/// storage-rel: ordered trees for tables and indexes, on top of the storage
/// layer. See docs/storage-rel.md.
pub const rel = @import("storage/rel/tree.zig");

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

test {
    std.testing.refAllDecls(@This());
    _ = vfs;
    _ = storage;
    _ = rel;
    _ = pager.format;
    _ = pager.cache;
    _ = pager.wal;
    _ = @import("pager/recovery_test.zig");
    _ = @import("pager/pager.zig");
}
