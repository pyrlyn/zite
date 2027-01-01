//! Storage layer: one key-value interface over interchangeable engines.
//!
//! Two engines implement it:
//!
//! * **LMDB Engine** (`lmdb.zig`): a thin wrapper over LMDB, the primary
//!   storage engine.
//! * **ZID Engine** (`zid.zig`): Zite's own B+tree over the Zite pager
//!   and write-ahead log, the fallback engine.
//!
//! Code above this layer only uses `Store`, `Txn` and `Cursor`. The engine
//! is picked at open time through `Config.engine` (default chosen at build
//! time with `-Ddefault-engine`), so switching engines changes no other
//! code. See docs/storage.md.
//!
//! Contract shared by both engines (checked by conformance_test.zig):
//!
//! * Keys are 1 to `max_key_len` bytes and ordered bytewise.
//! * One transaction at a time per store. A write transaction sees its own
//!   changes; nothing is visible to others before `commit`.
//! * Slices returned by `get` and cursors stay valid until the next call
//!   on the same transaction or cursor, or until the transaction ends.
//! * Every cursor must be closed before its transaction commits or aborts.
//! * `commit` with `Durability.full` returns only after the change is on
//!   stable storage (F_FULLFSYNC on macOS, fsync elsewhere).

const std = @import("std");
const build_options = @import("build_options");

/// True when the LMDB Engine is compiled in (`-Dlmdb=true`, the default).
pub const lmdb_enabled: bool = build_options.lmdb;

pub const lmdb = if (lmdb_enabled) @import("lmdb.zig") else struct {};
pub const zid = @import("zid.zig");

pub const EngineKind = enum { lmdb, zid };

/// Engine used when `Config.engine` is not set.
pub const default_engine: EngineKind = std.meta.stringToEnum(EngineKind, build_options.default_engine) orelse
    @compileError("-Ddefault-engine must be lmdb or zid");

/// Longest key accepted by every engine (LMDB's default limit).
pub const max_key_len: usize = 511;

/// Default LMDB map size: the largest the database may grow to.
pub const default_map_size: usize = 64 << 30;
/// Default ZID page size.
pub const default_page_size: u32 = 4096;
/// Default ZID page cache size in bytes, whatever the page size.
pub const default_cache_bytes: usize = 64 << 20;
/// Default ZID automatic checkpoint threshold, in log frames.
pub const default_autocheckpoint_frames: u32 = 65536;

pub const Durability = enum {
    /// No syncs. A crash can lose recent commits (LMDB: may corrupt).
    off,
    /// Commits are atomic; a power loss can lose the most recent ones.
    normal,
    /// A commit that returned is on stable storage.
    full,
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Database file path, relative to the working directory or absolute.
    /// Side files: `<path>-lock` (LMDB) or `<path>-wal` (ZID).
    path: [:0]const u8,
    engine: EngineKind = default_engine,
    /// Create the database if the file does not exist.
    create: bool = true,
    durability: Durability = .full,
    /// LMDB: maximum database size. ZID: address space reserved for
    /// memory-mapped reads (the file may grow past it; later pages are read
    /// through the cache).
    map_size: usize = default_map_size,
    /// ZID only: read transactions read clean pages straight from a
    /// read-only memory map of the main file instead of copying them into
    /// the page cache.
    mmap_reads: bool = true,
    /// ZID only: page size for a new database.
    page_size: u32 = default_page_size,
    /// ZID only: page cache size in pages; 0 means default_cache_bytes
    /// worth of pages.
    cache_pages: u32 = 0,
    /// ZID only: log frames that trigger an automatic checkpoint.
    autocheckpoint_frames: u32 = default_autocheckpoint_frames,
};

pub const Error = error{
    /// The engine was not compiled in (for example `-Dlmdb=false`).
    EngineNotCompiled,
    FileNotFound,
    DatabaseLocked,
    /// The system refused a lock because waiting for it would never end
    /// (LMDB Engine). Unlike `DatabaseLocked`, retrying does not help while
    /// the other locks are held.
    Deadlock,
    /// Zero-length key or key longer than `max_key_len`.
    InvalidKey,
    /// The key and value do not fit the engine's entry size limit.
    ValueTooLarge,
    /// Write on a read-only transaction.
    ReadOnly,
    /// Another transaction is open on the store.
    TransactionActive,
    /// The transaction still has open cursors.
    CursorsOpen,
    /// The database reached its size limit (LMDB map size, ZID page count).
    MapFull,
    /// The ZID page cache is full of pinned pages.
    CacheFull,
    /// A checksum, page type or structural check failed.
    Corrupt,
    /// An I/O or other engine error.
    StorageFailure,
    OutOfMemory,
};

pub const Mode = enum { read, write };

pub const Entry = struct { key: []const u8, value: []const u8 };

const LmdbStore = if (lmdb_enabled) *lmdb.Store else *anyopaque;
const LmdbTxn = if (lmdb_enabled) *lmdb.Txn else *anyopaque;
const LmdbCursor = if (lmdb_enabled) *lmdb.Cursor else *anyopaque;

pub fn checkKey(key: []const u8) Error!void {
    if (key.len == 0 or key.len > max_key_len) return error.InvalidKey;
}

pub const Store = union(EngineKind) {
    lmdb: LmdbStore,
    zid: *zid.Store,

    pub fn open(config: Config) Error!Store {
        return switch (config.engine) {
            .lmdb => if (comptime lmdb_enabled) .{ .lmdb = try lmdb.Store.open(config) } else error.EngineNotCompiled,
            .zid => .{ .zid = try zid.Store.open(config) },
        };
    }

    /// Closes the store. Every transaction must be finished.
    pub fn close(self: Store) void {
        switch (self) {
            .lmdb => |s| if (comptime lmdb_enabled) s.close() else unreachable,
            .zid => |s| s.close(),
        }
    }

    pub fn begin(self: Store, mode: Mode) Error!Txn {
        return switch (self) {
            .lmdb => |s| if (comptime lmdb_enabled) .{ .lmdb = try s.begin(mode) } else unreachable,
            .zid => |s| .{ .zid = try s.begin(mode) },
        };
    }

    pub fn kind(self: Store) EngineKind {
        return std.meta.activeTag(self);
    }
};

pub const Txn = union(EngineKind) {
    lmdb: LmdbTxn,
    zid: *zid.Txn,

    pub fn get(self: Txn, key: []const u8) Error!?[]const u8 {
        try checkKey(key);
        return switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) t.get(key) else unreachable,
            .zid => |t| t.get(key),
        };
    }

    /// Inserts or replaces.
    pub fn put(self: Txn, key: []const u8, value: []const u8) Error!void {
        try checkKey(key);
        return switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) t.put(key, value) else unreachable,
            .zid => |t| t.put(key, value),
        };
    }

    /// Returns true if the key existed.
    pub fn delete(self: Txn, key: []const u8) Error!bool {
        try checkKey(key);
        return switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) t.delete(key) else unreachable,
            .zid => |t| t.delete(key),
        };
    }

    pub fn cursor(self: Txn) Error!Cursor {
        return switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) .{ .lmdb = try t.cursor() } else unreachable,
            .zid => |t| .{ .zid = try t.cursor() },
        };
    }

    /// Checks the whole store as this transaction sees it and returns the
    /// number of entries, or `error.Corrupt`. Both engines: a scan forward
    /// and a scan backward find the same number of entries, strictly
    /// ordered, as the engine counts. ZID Engine only: every page is
    /// verified, reachable exactly once and a valid node of the tree or part
    /// of the freelist (see `zid_check.zig`). Reads the whole file.
    pub fn checkIntegrity(self: Txn, allocator: std.mem.Allocator) Error!u64 {
        const entries = switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) try t.checkIntegrity(allocator) else unreachable,
            .zid => |t| try t.checkIntegrity(allocator),
        };
        const c = try self.cursor();
        defer c.close();
        if (try scan(c, .gt) != entries or try scan(c, .lt) != entries) return error.Corrupt;
        return entries;
    }

    /// Entries from one end of the store to the other. Each key must compare
    /// as `direction` with the one before it.
    fn scan(c: Cursor, direction: std.math.Order) Error!u64 {
        var previous: [max_key_len]u8 = undefined;
        var previous_len: usize = 0;
        var entries: u64 = 0;
        var entry = if (direction == .gt) try c.first() else try c.last();
        while (entry) |e| : (entry = if (direction == .gt) try c.next() else try c.prev()) {
            if (e.key.len == 0 or e.key.len > max_key_len) return error.Corrupt;
            if (entries != 0 and std.mem.order(u8, e.key, previous[0..previous_len]) != direction) return error.Corrupt;
            @memcpy(previous[0..e.key.len], e.key);
            previous_len = e.key.len;
            entries += 1;
        }
        return entries;
    }

    /// Ends the transaction, making a write transaction's changes visible
    /// and, with `Durability.full`, durable. On error the transaction is
    /// ended and its changes are discarded, with one exception: if the ZID
    /// Engine fails to sync a commit already written to its log, the changes
    /// stay visible and whether they are durable is unknown until reopen.
    pub fn commit(self: Txn) Error!void {
        return switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) t.commit() else unreachable,
            .zid => |t| t.commit(),
        };
    }

    /// Ends the transaction and discards its changes.
    pub fn abort(self: Txn) void {
        switch (self) {
            .lmdb => |t| if (comptime lmdb_enabled) t.abort() else unreachable,
            .zid => |t| t.abort(),
        }
    }
};

/// Ordered iteration. `next`/`prev` on a fresh cursor act like
/// `first`/`last`. After any call returns null the position is
/// unspecified: seek again before moving.
pub const Cursor = union(EngineKind) {
    lmdb: LmdbCursor,
    zid: *zid.Cursor,

    pub fn first(self: Cursor) Error!?Entry {
        return switch (self) {
            .lmdb => |c| if (comptime lmdb_enabled) c.first() else unreachable,
            .zid => |c| c.first(),
        };
    }

    pub fn last(self: Cursor) Error!?Entry {
        return switch (self) {
            .lmdb => |c| if (comptime lmdb_enabled) c.last() else unreachable,
            .zid => |c| c.last(),
        };
    }

    /// Positions at the first entry whose key is >= `key`.
    pub fn seek(self: Cursor, key: []const u8) Error!?Entry {
        try checkKey(key);
        return switch (self) {
            .lmdb => |c| if (comptime lmdb_enabled) c.seek(key) else unreachable,
            .zid => |c| c.seek(key),
        };
    }

    pub fn next(self: Cursor) Error!?Entry {
        return switch (self) {
            .lmdb => |c| if (comptime lmdb_enabled) c.next() else unreachable,
            .zid => |c| c.next(),
        };
    }

    pub fn prev(self: Cursor) Error!?Entry {
        return switch (self) {
            .lmdb => |c| if (comptime lmdb_enabled) c.prev() else unreachable,
            .zid => |c| c.prev(),
        };
    }

    pub fn close(self: Cursor) void {
        switch (self) {
            .lmdb => |c| if (comptime lmdb_enabled) c.close() else unreachable,
            .zid => |c| c.close(),
        }
    }
};

/// Iterates keys in [start, end) (either bound optional) over a cursor.
/// The range does not own the cursor.
pub const Range = struct {
    cursor: Cursor,
    start: ?[]const u8,
    end: ?[]const u8,
    started: bool = false,

    pub fn next(self: *Range) Error!?Entry {
        const entry = if (self.started) try self.cursor.next() else blk: {
            self.started = true;
            break :blk if (self.start) |s| try self.cursor.seek(s) else try self.cursor.first();
        };
        const e = entry orelse return null;
        if (self.end) |end| {
            if (std.mem.order(u8, e.key, end) != .lt) return null;
        }
        return e;
    }
};

test {
    if (lmdb_enabled) _ = lmdb;
    _ = zid;
    _ = @import("zid_check.zig");
    _ = @import("conformance_test.zig");
}
