//! ZID Engine: Zite's own B+tree over the Zite pager and write-ahead log.
//!
//! Durability, atomic commits, checksums and crash recovery come from the
//! pager (src/pager). This file adds the tree. Ideas taken from the
//! benchmark prototype: slotted pages with cells growing from the page end,
//! word-at-a-time key comparison, and an append-friendly split (a key added
//! past the end of the rightmost leaf starts a new page instead of halving
//! the old one), which keeps sequentially loaded trees nearly full.
//!
//! Node layout (inside the page payload, after the pager's page header):
//!
//! | Offset | Size | Field                                         |
//! |--------|------|-----------------------------------------------|
//! | 0      | 2    | number of cells                               |
//! | 2      | 2    | start of the cell area (cells run to the end) |
//! | 4      | 2    | bytes of dead cells (reclaimed by compaction) |
//! | 6      | 2    | reserved, 0                                   |
//! | 8      | 4    | branch: leftmost child; leaf: 0               |
//! | 12     | 2*n  | cell offsets, in key order                    |
//!
//! Leaf cell: key length u16, value length u16, key, value.
//! Branch cell: key length u16, child u32, key. Child i (i > 0) holds keys
//! >= key i-1; the leftmost child holds keys below key 0.
//!
//! Page 1 is the meta page: root page, tree height and entry count.
//!
//! A delete that leaves a node nearly empty merges it with a neighbour if
//! both fit on one page; an empty leaf is always freed. The pager cuts free
//! pages off the end of the file at a checkpoint.
//!
//! Limitations: no overflow pages (see `maxEntrySize`), calls from one
//! thread at a time.

const std = @import("std");
const api = @import("api.zig");
const vfs = @import("../os/vfs.zig");
const pager_mod = @import("../pager/pager.zig");
const format = @import("../pager/format.zig");
const zid_check = @import("zid_check.zig");

const Pager = pager_mod.Pager;
const Page = pager_mod.Page;
const PageNumber = format.PageNumber;
const PageType = format.PageType;

const first_engine_type: u8 = @backingInt(PageType.first_engine_type);
pub const meta_page_type: PageType = @fromBackingInt(first_engine_type);
pub const leaf_page_type: PageType = @fromBackingInt(first_engine_type + 1);
pub const branch_page_type: PageType = @fromBackingInt(first_engine_type + 2);

pub const meta_page: PageNumber = 1;
const meta_magic: u32 = 0x3144495A; // "ZID1"
const meta_version: u32 = 1;
const meta_magic_offset = 0;
const meta_version_offset = 4;
const meta_root_offset = 8;
const meta_height_offset = 12;
const meta_count_offset = 16;

// The node layout above; zid_check.zig reads it too.
pub const count_offset = 0;
pub const cell_start_offset = 2;
pub const garbage_offset = 4;
pub const reserved_offset = 6;
pub const child_offset = 8;
pub const node_header_size = 12;
pub const slot_size = 2;
pub const leaf_cell_header = 4;
pub const branch_cell_header = 6;
pub const branch_child_in_cell = 2;
pub const leaf_value_len_in_cell = 2;
/// Split bound: an entry may take at most 1/3 of a node, so any split of a
/// full node plus one entry leaves both halves within a page.
const entry_fraction = 3;
pub const max_height = 16;
/// A delete that leaves less than 1/4 of a node in use tries to merge it. A
/// split leaves about half on both sides, so a merged page is far from the
/// next merge, and a split page too.
const merge_fraction = 4;

const wal_suffix = "-wal";
const max_path_len = 4096;

// --- node helpers -------------------------------------------------------

inline fn rd16(p: []const u8, off: usize) usize {
    return std.mem.readInt(u16, p[off..][0..2], .little);
}
inline fn wr16(p: []u8, off: usize, v: usize) void {
    std.mem.writeInt(u16, p[off..][0..2], @intCast(v), .little);
}
inline fn rd32(p: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, p[off..][0..4], .little);
}
inline fn wr32(p: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, p[off..][0..4], v, .little);
}

inline fn cellCount(p: []const u8) usize {
    return rd16(p, count_offset);
}
inline fn slotAt(p: []const u8, i: usize) usize {
    return rd16(p, node_header_size + slot_size * i);
}
fn leafKey(p: []const u8, i: usize) []const u8 {
    const o = slotAt(p, i);
    return p[o + leaf_cell_header ..][0..rd16(p, o)];
}
fn leafValue(p: []const u8, i: usize) []const u8 {
    const o = slotAt(p, i);
    const kl = rd16(p, o);
    return p[o + leaf_cell_header + kl ..][0..rd16(p, o + leaf_value_len_in_cell)];
}
fn leafCellLen(p: []const u8, i: usize) usize {
    const o = slotAt(p, i);
    return leaf_cell_header + rd16(p, o) + rd16(p, o + leaf_value_len_in_cell);
}
fn branchKey(p: []const u8, i: usize) []const u8 {
    const o = slotAt(p, i);
    return p[o + branch_cell_header ..][0..rd16(p, o)];
}
fn branchCellChild(p: []const u8, i: usize) PageNumber {
    return rd32(p, slotAt(p, i) + branch_child_in_cell);
}
fn branchChild(p: []const u8, i: usize) PageNumber {
    if (i == 0) return rd32(p, child_offset);
    return branchCellChild(p, i - 1);
}
fn setBranchChild(p: []u8, i: usize, child: PageNumber) void {
    wr32(p, if (i == 0) child_offset else slotAt(p, i - 1) + branch_child_in_cell, child);
}
fn freeSpace(p: []const u8) usize {
    return rd16(p, cell_start_offset) - (node_header_size + slot_size * cellCount(p));
}
fn initNode(p: []u8) void {
    @memset(p[0..node_header_size], 0);
    wr16(p, cell_start_offset, p.len);
}

/// Bytewise order, eight bytes at a time.
fn order(a: []const u8, b: []const u8) std.math.Order {
    const word = @sizeOf(u64);
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i + word <= n) : (i += word) {
        const x = std.mem.readInt(u64, a[i..][0..word], .big);
        const y = std.mem.readInt(u64, b[i..][0..word], .big);
        if (x != y) return std.math.order(x, y);
    }
    while (i < n) : (i += 1) {
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return std.math.order(a.len, b.len);
}

const Bound = struct { index: usize, found: bool };

fn leafLowerBound(p: []const u8, key: []const u8) Bound {
    var lo: usize = 0;
    var hi: usize = cellCount(p);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (order(leafKey(p, mid), key) == .lt) lo = mid + 1 else hi = mid;
    }
    return .{ .index = lo, .found = lo < cellCount(p) and order(leafKey(p, lo), key) == .eq };
}

/// Index of the child that holds `key`: the number of keys <= key.
fn branchUpperBound(p: []const u8, key: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = cellCount(p);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (order(branchKey(p, mid), key) != .gt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn reserveCell(p: []u8, i: usize, len: usize) usize {
    const n = cellCount(p);
    const start = rd16(p, cell_start_offset) - len;
    wr16(p, cell_start_offset, start);
    const slots = node_header_size;
    if (i < n) std.mem.copyBackwards(u8, p[slots + slot_size * (i + 1) .. slots + slot_size * (n + 1)], p[slots + slot_size * i .. slots + slot_size * n]);
    wr16(p, slots + slot_size * i, start);
    wr16(p, count_offset, n + 1);
    return start;
}
fn leafInsert(p: []u8, i: usize, key: []const u8, value: []const u8) void {
    const o = reserveCell(p, i, leaf_cell_header + key.len + value.len);
    wr16(p, o, key.len);
    wr16(p, o + leaf_value_len_in_cell, value.len);
    @memcpy(p[o + leaf_cell_header ..][0..key.len], key);
    @memcpy(p[o + leaf_cell_header + key.len ..][0..value.len], value);
}
fn branchInsert(p: []u8, i: usize, key: []const u8, child: PageNumber) void {
    const o = reserveCell(p, i, branch_cell_header + key.len);
    wr16(p, o, key.len);
    wr32(p, o + branch_child_in_cell, child);
    @memcpy(p[o + branch_cell_header ..][0..key.len], key);
}
fn removeCell(p: []u8, i: usize, len: usize) void {
    const n = cellCount(p);
    const slots = node_header_size;
    std.mem.copyForwards(u8, p[slots + slot_size * i .. slots + slot_size * (n - 1)], p[slots + slot_size * (i + 1) .. slots + slot_size * n]);
    wr16(p, count_offset, n - 1);
    wr16(p, garbage_offset, rd16(p, garbage_offset) + len);
}

/// Rewrites the node without dead cells.
fn compact(p: []u8, scratch: []u8, leaf: bool) void {
    @memcpy(scratch[0..p.len], p);
    const t = scratch[0..p.len];
    const child = rd32(t, child_offset);
    initNode(p);
    wr32(p, child_offset, child);
    for (0..cellCount(t)) |i| {
        if (leaf) leafInsert(p, i, leafKey(t, i), leafValue(t, i)) else branchInsert(p, i, branchKey(t, i), branchCellChild(t, i));
    }
}

/// Bytes of a node that slots and live cells take. A merge needs the sum of
/// both nodes to fit in `nodeCapacity`.
fn usedSpace(p: []const u8) usize {
    return p.len - rd16(p, cell_start_offset) - rd16(p, garbage_offset) + slot_size * cellCount(p);
}
fn nodeCapacity(p: []const u8) usize {
    return p.len - node_header_size;
}

/// Removes child `i` and one separator next to it. The keys the child was
/// for now belong to its left neighbour, or to the right one if it was the
/// leftmost child. The branch must have a separator.
fn removeChild(p: []u8, i: usize) void {
    if (i == 0) wr32(p, child_offset, branchCellChild(p, 0));
    const cell = i -| 1;
    removeCell(p, cell, branch_cell_header + branchKey(p, cell).len);
}

fn makeRoom(p: []u8, need: usize, scratch: []u8, leaf: bool) bool {
    if (freeSpace(p) >= need) return true;
    if (freeSpace(p) + rd16(p, garbage_offset) < need) return false;
    compact(p, scratch, leaf);
    return true;
}

fn mapError(err: anyerror) api.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.CacheFull => error.CacheFull,
        error.DatabaseFull => error.MapFull,
        error.DatabaseLocked => error.DatabaseLocked,
        error.FileNotFound => error.FileNotFound,
        error.Corrupt, error.ChecksumMismatch, error.MisdirectedPage, error.UnexpectedPageType, error.CorruptFreelist, error.CorruptHeader, error.NotADatabase, error.ShortRead, error.PageOutOfRange, error.InvalidPageSize => error.Corrupt,
        else => error.StorageFailure,
    };
}

/// Largest key + value the engine stores for a page size.
pub fn maxEntrySize(page_size: u32) usize {
    const payload = page_size - format.PageHeader.size;
    return (payload - node_header_size) / entry_fraction - slot_size - leaf_cell_header;
}

// --- store --------------------------------------------------------------

pub const Store = struct {
    allocator: std.mem.Allocator,
    /// The files `open` opened, closed with the store. Null when the caller
    /// brought its own (`openFiles`).
    files: ?Files,
    pager: Pager,
    root: PageNumber,
    height: u32,
    count: u64,
    max_entry: usize,
    writer: bool = false,
    readers: u32 = 0,

    const Files = struct { main: vfs.OsFile, wal: vfs.OsFile };

    /// Opens the store on files the caller owns and keeps alive until after
    /// `close`, for example `vfs.MemFile` in crash tests. An empty `main` is
    /// a new database. `config.path` is not used.
    pub fn openFiles(config: api.Config, main: vfs.File, wal: vfs.File) api.Error!*Store {
        const self = try allocStore(config, null);
        errdefer config.allocator.destroy(self);
        self.attach(config, main, wal, false) catch |err| return mapError(err);
        return self;
    }

    fn allocStore(config: api.Config, files: ?Files) !*Store {
        const self = try config.allocator.create(Store);
        self.* = .{
            .allocator = config.allocator,
            .files = files,
            .pager = undefined,
            .root = 0,
            .height = 0,
            .count = 0,
            .max_entry = 0,
        };
        return self;
    }

    pub fn open(config: api.Config) api.Error!*Store {
        return openInner(config) catch |err| mapError(err);
    }

    fn openInner(config: api.Config) !*Store {
        const cwd = std.Io.Dir.cwd();
        var wal_path_buf: [max_path_len]u8 = undefined;
        const wal_path = try std.fmt.bufPrint(&wal_path_buf, "{s}" ++ wal_suffix, .{config.path});

        var created = false;
        var main = vfs.OsFile.open(config.io, cwd, config.path, .{ .mode = .open_existing }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (!config.create) return err;
                created = true;
                break :blk try vfs.OsFile.open(config.io, cwd, config.path, .{ .mode = .create_new });
            },
            else => return err,
        };
        errdefer main.close();
        var wal = try vfs.OsFile.open(config.io, cwd, wal_path, .{ .mode = .open_or_create, .lock = false });
        errdefer wal.close();

        const self = try allocStore(config, .{ .main = main, .wal = wal });
        errdefer config.allocator.destroy(self);
        try self.attach(config, self.files.?.main.file(), self.files.?.wal.file(), created);
        return self;
    }

    /// Opens or creates the database on `main` and `wal`. `created` is true
    /// when this open created the main file.
    fn attach(self: *Store, config: api.Config, main: vfs.File, wal: vfs.File, created: bool) !void {
        // `page_size` only matters for a new database (Pager.create checks
        // it); an existing one keeps its own, so an invalid value here must
        // not stop a reopen.
        const cache_page_size = if (format.isValidPageSize(config.page_size)) config.page_size else api.default_page_size;
        const options: pager_mod.Options = .{
            .page_size = config.page_size,
            .cache_pages = if (config.cache_pages != 0) config.cache_pages else @intCast(api.default_cache_bytes / cache_page_size),
            .synchronous = switch (config.durability) {
                .off => .off,
                .normal => .normal,
                .full => .full,
            },
            .autocheckpoint_frames = config.autocheckpoint_frames,
            .mmap_size = if (config.mmap_reads) config.map_size else 0,
        };
        // A main file without a header page, or with nothing but the header
        // page, is a creation that did not finish: the process stopped (or
        // the first open failed) between creating the file and committing
        // the meta page. With `create`, finish it instead of refusing the
        // file as corrupt forever.
        const empty = try main.length() == 0;
        self.pager = blk: {
            if (created and empty) break :blk try Pager.create(config.allocator, main, wal, options);
            if (config.create and empty) {
                // The log may still hold a committed header page (with
                // durability off the main file write can be lost): open first.
                break :blk Pager.open(config.allocator, main, wal, options) catch |err| switch (err) {
                    error.NotADatabase => try Pager.create(config.allocator, main, wal, options),
                    else => return err,
                };
            }
            break :blk try Pager.open(config.allocator, main, wal, options);
        };
        errdefer self.pager.deinit();
        if (config.create and self.pager.pageCount() <= meta_page) {
            try self.initNew();
        } else {
            var meta = try self.pager.get(meta_page);
            defer meta.release();
            if (meta.pageType() != meta_page_type) return error.Corrupt;
            const m = meta.payload();
            if (rd32(m, meta_magic_offset) != meta_magic or rd32(m, meta_version_offset) != meta_version) return error.Corrupt;
            self.root = rd32(m, meta_root_offset);
            self.height = rd32(m, meta_height_offset);
            self.count = std.mem.readInt(u64, m[meta_count_offset..][0..8], .little);
            if (self.height == 0 or self.height > max_height or self.root <= meta_page or self.root >= self.pager.pageCount()) return error.Corrupt;
        }
        self.max_entry = maxEntrySize(self.pager.pageSize());
    }

    /// Writes the meta page and an empty root leaf into a database that
    /// holds only its header page, and commits them.
    fn initNew(self: *Store) !void {
        {
            var meta = try self.pager.allocate(meta_page_type);
            defer meta.release();
            // Only the header page exists, so the freelist is empty and
            // the first page allocated is the meta page.
            if (meta.number != meta_page) return error.Corrupt;
            var leaf = try self.pager.allocate(leaf_page_type);
            defer leaf.release();
            initNode(leaf.payload());
            self.root = leaf.number;
            self.height = 1;
            self.count = 0;
            const m = meta.payload();
            wr32(m, meta_magic_offset, meta_magic);
            wr32(m, meta_version_offset, meta_version);
        }
        try self.writeMeta(self.root, self.height, 0);
        try self.pager.commit();
    }

    fn writeMeta(self: *Store, root: PageNumber, height: u32, count: u64) !void {
        var meta = try self.pager.get(meta_page);
        defer meta.release();
        const m = meta.payload();
        wr32(m, meta_root_offset, root);
        wr32(m, meta_height_offset, height);
        std.mem.writeInt(u64, m[meta_count_offset..][0..8], count, .little);
        meta.markDirty();
    }

    /// Checkpoints the log into the main file and closes. Every
    /// transaction must be finished.
    pub fn close(self: *Store) void {
        std.debug.assert(!self.writer and self.readers == 0);
        self.pager.checkpoint() catch {};
        self.pager.deinit();
        if (self.files) |*files| {
            files.wal.close();
            files.main.close();
        }
        self.allocator.destroy(self);
    }

    /// Entries in the tree as of the last commit.
    pub fn entryCount(self: *const Store) u64 {
        return self.count;
    }

    pub fn begin(self: *Store, mode: api.Mode) api.Error!*Txn {
        if (mode == .write and self.writer) return error.TransactionActive;
        const txn = try self.allocator.create(Txn);
        errdefer self.allocator.destroy(txn);
        const scratch = try self.allocator.alloc(u8, self.pager.pageSize());
        txn.* = .{
            .store = self,
            .write = mode == .write,
            .snapshot = if (mode == .write) null else self.pager.beginSnapshot(),
            .root = self.root,
            .height = self.height,
            .count = self.count,
            .scratch = scratch,
        };
        if (mode == .write) self.writer = true else self.readers += 1;
        return txn;
    }
};

const Path = struct {
    /// The branches on the way, and in the end the leaf.
    pages: [max_height]PageNumber = undefined,
    indexes: [max_height]usize = undefined,
    /// True while every step so far went to the last child.
    rightmost: [max_height]bool = undefined,
};

pub const Txn = struct {
    store: *Store,
    write: bool,
    /// What a read transaction sees; null in a write transaction.
    snapshot: ?pager_mod.Snapshot,
    root: PageNumber,
    height: u32,
    count: u64,
    version: u64 = 0,
    held: ?Page = null,
    /// A put or delete failed after it had begun to change the tree. The tree
    /// of this transaction may miss entries or have lost a page, so it can
    /// only be thrown away.
    broken: bool = false,
    cursors: u32 = 0,
    /// The open cursors, linked through `Cursor.next_open`.
    open_cursors: ?*Cursor = null,
    scratch: []u8,

    fn release(self: *Txn) void {
        if (self.held) |*page| page.release();
        self.held = null;
    }

    fn pager(self: *Txn) *Pager {
        return &self.store.pager;
    }

    /// Walks branch levels to the leaf for `key`, recording the path.
    fn descend(self: *Txn, key: []const u8, path: *Path) !PageNumber {
        var number = self.root;
        var rightmost = true;
        var level: usize = 0;
        while (level + 1 < self.height) : (level += 1) {
            var page = try self.fetch(number);
            defer page.release();
            if (page.pageType() != branch_page_type) return error.Corrupt;
            const p = page.payload();
            const index = branchUpperBound(p, key);
            rightmost = rightmost and index == cellCount(p);
            path.pages[level] = number;
            path.indexes[level] = index;
            path.rightmost[level] = rightmost;
            number = branchChild(p, index);
        }
        path.pages[level] = number;
        path.rightmost[level] = rightmost;
        return number;
    }

    /// Read access to a page: as of the snapshot in read transactions,
    /// the newest version (writable) in write transactions.
    fn fetch(self: *Txn, number: PageNumber) !Page {
        if (self.broken) return error.BrokenTransaction;
        return if (self.snapshot) |snapshot| self.pager().getSnapshot(snapshot, number) else self.pager().get(number);
    }

    fn getLeaf(self: *Txn, number: PageNumber) !Page {
        var page = try self.fetch(number);
        if (page.pageType() != leaf_page_type) {
            page.release();
            return error.Corrupt;
        }
        return page;
    }

    pub fn get(self: *Txn, key: []const u8) api.Error!?[]const u8 {
        return self.getInner(key) catch |err| mapError(err);
    }

    fn getInner(self: *Txn, key: []const u8) !?[]const u8 {
        self.release();
        var path: Path = .{};
        var page = try self.getLeaf(try self.descend(key, &path));
        const p = page.payload();
        const bound = leafLowerBound(p, key);
        if (!bound.found) {
            page.release();
            return null;
        }
        self.held = page;
        return leafValue(p, bound.index);
    }

    pub fn put(self: *Txn, key: []const u8, value: []const u8) api.Error!void {
        if (!self.write) return error.ReadOnly;
        if (key.len + value.len > self.store.max_entry) return error.ValueTooLarge;
        self.putInner(key, value) catch |err| return mapError(err);
    }

    fn putInner(self: *Txn, key: []const u8, value: []const u8) !void {
        self.release();
        self.version += 1;
        var path: Path = .{};
        const level = self.height - 1;
        var sep_buf: [api.max_key_len]u8 = undefined;
        var sep_len: usize = 0;
        const right_number: PageNumber = blk: {
            var leaf = try self.getLeaf(try self.descend(key, &path));
            defer leaf.release();
            // From here on an error leaves a half-done change behind.
            errdefer self.broken = true;
            const p = leaf.payload();
            const bound = leafLowerBound(p, key);
            if (bound.found) {
                const old = leafValue(p, bound.index);
                if (old.len == value.len) {
                    @memcpy(@constCast(old), value);
                    leaf.markDirty();
                    return;
                }
                removeCell(p, bound.index, leafCellLen(p, bound.index));
            } else {
                self.count += 1;
            }
            leaf.markDirty();
            const need = leaf_cell_header + key.len + value.len + slot_size;
            if (makeRoom(p, need, self.scratch, true)) {
                leafInsert(p, bound.index, key, value);
                return;
            }
            // Split the leaf.
            const t = self.scratch[0..p.len];
            compact(p, t, true); // drop dead cells so sizes below are exact
            @memcpy(t, p);
            const n = cellCount(t);
            const i = bound.index;
            var split: usize = n;
            if (!(i == n and path.rightmost[level])) {
                var total: usize = leaf_cell_header + key.len + value.len + slot_size;
                for (0..n) |j| total += leafCellLen(t, j) + slot_size;
                var acc: usize = 0;
                var j: usize = 0;
                while (j <= n) : (j += 1) {
                    const size = slot_size + if (j == i) leaf_cell_header + key.len + value.len else leafCellLen(t, if (j < i) j else j - 1);
                    if (acc + size > total / 2 and j > 0) break;
                    acc += size;
                }
                split = @max(@min(j, n), 1);
            }
            var right = try self.pager().allocate(leaf_page_type);
            defer right.release();
            const r = right.payload();
            initNode(p);
            initNode(r);
            for (0..n + 1) |j| {
                const dst = if (j < split) p else r;
                if (j == i) {
                    leafInsert(dst, cellCount(dst), key, value);
                } else {
                    const s = if (j < i) j else j - 1;
                    leafInsert(dst, cellCount(dst), leafKey(t, s), leafValue(t, s));
                }
            }
            right.markDirty();
            const first_key = leafKey(r, 0);
            @memcpy(sep_buf[0..first_key.len], first_key);
            sep_len = first_key.len;
            break :blk right.number;
        };
        errdefer self.broken = true;
        try self.insertParent(&path, @as(isize, @intCast(level)) - 1, sep_buf[0..sep_len], right_number);
    }

    fn insertParent(self: *Txn, path: *const Path, level: isize, sep: []const u8, child: PageNumber) !void {
        if (level < 0) {
            if (self.height >= max_height) return error.DatabaseFull;
            var root = try self.pager().allocate(branch_page_type);
            defer root.release();
            const p = root.payload();
            initNode(p);
            wr32(p, child_offset, self.root);
            branchInsert(p, 0, sep, child);
            root.markDirty();
            self.root = root.number;
            self.height += 1;
            return;
        }
        const lv: usize = @intCast(level);
        var promoted_buf: [api.max_key_len]u8 = undefined;
        var promoted_len: usize = 0;
        const right_number: PageNumber = blk: {
            var page = try self.pager().get(path.pages[lv]);
            defer page.release();
            const p = page.payload();
            const index = path.indexes[lv];
            page.markDirty();
            if (makeRoom(p, branch_cell_header + sep.len + slot_size, self.scratch, false)) {
                branchInsert(p, index, sep, child);
                return;
            }
            const t = self.scratch[0..p.len];
            compact(p, t, false);
            @memcpy(t, p);
            const n = cellCount(t);
            var split: usize = n;
            if (!(index == n and path.rightmost[lv])) {
                var total: usize = branch_cell_header + sep.len + slot_size;
                for (0..n) |j| total += branch_cell_header + branchKey(t, j).len + slot_size;
                var acc: usize = 0;
                var j: usize = 0;
                while (j <= n) : (j += 1) {
                    const key_len = if (j == index) sep.len else branchKey(t, if (j < index) j else j - 1).len;
                    const size = branch_cell_header + key_len + slot_size;
                    if (acc + size > total / 2 and j > 0) break;
                    acc += size;
                }
                split = @max(@min(j, n), 1);
            }
            var right = try self.pager().allocate(branch_page_type);
            defer right.release();
            const r = right.payload();
            const leftmost = rd32(t, child_offset);
            initNode(p);
            initNode(r);
            wr32(p, child_offset, leftmost);
            for (0..n + 1) |j| {
                var key: []const u8 = undefined;
                var ch: PageNumber = undefined;
                if (j == index) {
                    key = sep;
                    ch = child;
                } else {
                    const s = if (j < index) j else j - 1;
                    key = branchKey(t, s);
                    ch = branchCellChild(t, s);
                }
                if (j < split) {
                    branchInsert(p, cellCount(p), key, ch);
                } else if (j == split) {
                    @memcpy(promoted_buf[0..key.len], key);
                    promoted_len = key.len;
                    wr32(r, child_offset, ch);
                } else {
                    branchInsert(r, cellCount(r), key, ch);
                }
            }
            right.markDirty();
            break :blk right.number;
        };
        try self.insertParent(path, level - 1, promoted_buf[0..promoted_len], right_number);
    }

    pub fn delete(self: *Txn, key: []const u8) api.Error!bool {
        if (!self.write) return error.ReadOnly;
        return self.deleteInner(key) catch |err| mapError(err);
    }

    fn deleteInner(self: *Txn, key: []const u8) !bool {
        self.release();
        var path: Path = .{};
        var leaf = try self.getLeaf(try self.descend(key, &path));
        const cells_left = blk: {
            defer leaf.release();
            const p = leaf.payload();
            const bound = leafLowerBound(p, key);
            if (!bound.found) return false;
            self.version += 1;
            removeCell(p, bound.index, leafCellLen(p, bound.index));
            leaf.markDirty();
            self.count -= 1;
            if (self.height == 1 or !isNearlyEmpty(p)) return true;
            break :blk cellCount(p);
        };
        // A page in use cannot be freed. The tree changed, so the cursors
        // find their place again by key on their next move.
        var open = self.open_cursors;
        while (open) |c| : (open = c.next_open) c.releaseLeaf();
        // An error here leaves a page that is neither in the tree nor free.
        errdefer self.broken = true;
        try self.reclaim(&path, cells_left == 0);
        return true;
    }

    fn isNearlyEmpty(p: []const u8) bool {
        return usedSpace(p) < nodeCapacity(p) / merge_fraction;
    }

    /// Frees or merges the nearly empty leaf at the end of `path`, then the
    /// branches above it that this leaves nearly empty.
    ///
    /// A merge reads the pages it needs before it changes one. If such a
    /// read fails, the pages stay as they are: the delete itself is done,
    /// and whoever needs the page next gets the error.
    fn reclaim(self: *Txn, path: *const Path, leaf_is_empty: bool) !void {
        var level: usize = self.height - 1;
        if (leaf_is_empty) {
            level = try self.freeEmptyLeaf(path) orelse return self.dropEmptyRoots();
        }
        while (level > 0) : (level -= 1) {
            if (!try self.mergeNode(path, level)) break;
        }
        try self.dropEmptyRoots();
    }

    /// Takes the empty leaf at the end of `path` out of the tree. A branch
    /// can have a single child (see the append-friendly split), so branches
    /// that led only to this leaf go with it. Returns the level of the
    /// branch that lost a child; null, with nothing changed, if the whole
    /// tree leads only to this leaf.
    fn freeEmptyLeaf(self: *Txn, path: *const Path) !?usize {
        const leaf_level: usize = self.height - 1;
        var level = leaf_level;
        while (level > 0) {
            level -= 1;
            var page = self.pager().get(path.pages[level]) catch return null;
            defer page.release();
            const p = page.payload();
            if (cellCount(p) == 0) continue;
            removeChild(p, path.indexes[level]);
            page.markDirty();
            break;
        } else return null;
        for (path.pages[level + 1 .. leaf_level + 1]) |number| try self.pager().free(number);
        return level;
    }

    /// Merges the node of `path` at `level` with a neighbour if it is nearly
    /// empty and they fit on one page. True if the parent is nearly empty
    /// afterwards.
    fn mergeNode(self: *Txn, path: *const Path, level: usize) !bool {
        const is_leaf = level + 1 == self.height;
        var parent = self.pager().get(path.pages[level - 1]) catch return false;
        defer parent.release();
        const pp = parent.payload();
        const index = path.indexes[level - 1];
        const separators = cellCount(pp);
        // An only child has no neighbour here, but its parent may have one.
        if (separators == 0) return true;
        {
            var node = self.pager().get(path.pages[level]) catch return false;
            defer node.release();
            if (!isNearlyEmpty(node.payload())) return false;
        }

        // The left neighbour first: a merge then empties this page, which is
        // more often the newer one.
        if (index > 0 and try self.mergeChildren(&parent, index - 1, is_leaf)) return isNearlyEmpty(pp);
        if (index < separators and try self.mergeChildren(&parent, index, is_leaf)) return isNearlyEmpty(pp);
        return false;
    }

    /// Puts everything from children `index` and `index + 1` of `parent` on
    /// one page and frees the other, if it all fits. False if not. The page
    /// nearer to the start of the file stays: a checkpoint can cut off only
    /// free pages at the end.
    fn mergeChildren(self: *Txn, parent: *Page, index: usize, is_leaf: bool) !bool {
        const pp = parent.payload();
        const left_number = branchChild(pp, index);
        const right_number = branchChild(pp, index + 1);
        {
            var left = self.pager().get(left_number) catch return false;
            defer left.release();
            var right = self.pager().get(right_number) catch return false;
            defer right.release();
            const wanted = if (is_leaf) leaf_page_type else branch_page_type;
            if (left.pageType() != wanted or right.pageType() != wanted) return false;
            const l = left.payload();
            const r = right.payload();
            const separator = branchKey(pp, index);
            var need = usedSpace(r);
            // The separator comes down as the key of right's leftmost child.
            if (!is_leaf) need += branch_cell_header + separator.len + slot_size;
            if (!makeRoom(l, need, self.scratch, is_leaf)) return false;
            if (is_leaf) {
                for (0..cellCount(r)) |i| leafInsert(l, cellCount(l), leafKey(r, i), leafValue(r, i));
            } else {
                branchInsert(l, cellCount(l), separator, rd32(r, child_offset));
                for (0..cellCount(r)) |i| branchInsert(l, cellCount(l), branchKey(r, i), branchCellChild(r, i));
            }
            left.markDirty();
            if (right_number < left_number) {
                @memcpy(r, l);
                right.markDirty();
            }
        }
        removeChild(pp, index + 1);
        setBranchChild(pp, index, @min(left_number, right_number));
        parent.markDirty();
        try self.pager().free(@max(left_number, right_number));
        return true;
    }

    /// While the root is a branch with a single child, makes the child the
    /// root.
    fn dropEmptyRoots(self: *Txn) !void {
        while (self.height > 1) {
            const child = blk: {
                var root = self.pager().get(self.root) catch return;
                defer root.release();
                if (cellCount(root.payload()) != 0) return;
                break :blk branchChild(root.payload(), 0);
            };
            const old = self.root;
            self.root = child;
            self.height -= 1;
            try self.pager().free(old);
        }
    }

    /// Checks every page of the database as this transaction sees it: the
    /// tree, the freelist and that nothing else is in the file. Fails with
    /// the specific problem (see `zid_check.Problem`).
    pub fn checkStructure(self: *Txn, allocator: std.mem.Allocator) zid_check.Error!zid_check.Stats {
        self.release();
        return zid_check.check(allocator, self.pager(), .{ .snapshot = self.snapshot, .root = self.root, .height = self.height, .entries = self.count });
    }

    /// `checkStructure` with the errors of the storage interface. Returns
    /// the number of entries.
    pub fn checkIntegrity(self: *Txn, allocator: std.mem.Allocator) api.Error!u64 {
        if (self.broken) return error.StorageFailure;
        const stats = self.checkStructure(allocator) catch |err| {
            return if (zid_check.isProblem(err)) error.Corrupt else mapError(err);
        };
        return stats.entries;
    }

    pub fn cursor(self: *Txn) api.Error!*Cursor {
        const c = try self.store.allocator.create(Cursor);
        c.* = .{ .txn = self, .next_open = self.open_cursors };
        self.open_cursors = c;
        self.cursors += 1;
        return c;
    }

    pub fn commit(self: *Txn) api.Error!void {
        if (self.cursors != 0) return error.CursorsOpen;
        self.release();
        if (!self.write) {
            self.finish();
            return;
        }
        const store = self.store;
        const frames_before = store.pager.walFrames();
        if (self.broken) {
            store.pager.rollback() catch {};
            self.finish();
            return error.StorageFailure;
        }
        self.commitInner() catch |err| {
            // If the log sync failed, the commit frame is already in the log
            // and the pager keeps the transaction (see Pager.commit): follow
            // the new tree, or reads would start from a root that was split.
            if (store.pager.walFrames() != frames_before) {
                store.root = self.root;
                store.height = self.height;
                store.count = self.count;
            }
            store.pager.rollback() catch {};
            self.finish();
            return mapError(err);
        };
        store.root = self.root;
        store.height = self.height;
        store.count = self.count;
        self.finish();
    }

    fn commitInner(self: *Txn) !void {
        const store = self.store;
        if (self.root != store.root or self.height != store.height or self.count != store.count) {
            try store.writeMeta(self.root, self.height, self.count);
        }
        try store.pager.commit();
    }

    pub fn abort(self: *Txn) void {
        std.debug.assert(self.cursors == 0);
        self.release();
        if (self.write) self.store.pager.rollback() catch {};
        self.finish();
    }

    fn finish(self: *Txn) void {
        const store = self.store;
        if (self.snapshot) |snapshot| store.pager.endSnapshot(snapshot);
        if (self.write) store.writer = false else store.readers -= 1;
        store.allocator.free(self.scratch);
        store.allocator.destroy(self);
    }
};

pub const Cursor = struct {
    txn: *Txn,
    next_open: ?*Cursor,
    path: Path = .{},
    leaf: ?Page = null,
    index: usize = 0,
    state: enum { fresh, positioned, done } = .fresh,
    version: u64 = 0,
    key_buf: [api.max_key_len]u8 = undefined,
    key_len: usize = 0,

    const Edge = enum { first, last };

    fn releaseLeaf(self: *Cursor) void {
        if (self.leaf) |*page| page.release();
        self.leaf = null;
    }

    fn setLeaf(self: *Cursor, number: PageNumber) !void {
        self.releaseLeaf();
        self.state = .done;
        self.leaf = try self.txn.getLeaf(number);
    }

    fn leafPayload(self: *Cursor) []u8 {
        return self.leaf.?.payload();
    }

    /// Descends from branch `from` (page `number`) to a leaf edge.
    fn descendEdge(self: *Cursor, from: usize, start: PageNumber, edge: Edge) !void {
        var number = start;
        var level = from;
        while (level + 1 < self.txn.height) : (level += 1) {
            var page = try self.txn.fetch(number);
            defer page.release();
            if (page.pageType() != branch_page_type) return error.Corrupt;
            const p = page.payload();
            const index = if (edge == .first) 0 else cellCount(p);
            self.path.pages[level] = number;
            self.path.indexes[level] = index;
            number = branchChild(p, index);
        }
        try self.setLeaf(number);
        self.index = if (edge == .first) 0 else cellCount(self.leafPayload());
    }

    /// Moves to the next (or previous) leaf. False at the end of the tree.
    fn stepLeaf(self: *Cursor, forward: bool) !bool {
        if (self.txn.height < 2) return false;
        var level: usize = self.txn.height - 1;
        while (level > 0) {
            level -= 1;
            var page = try self.txn.fetch(self.path.pages[level]);
            defer page.release();
            const p = page.payload();
            const index = self.path.indexes[level];
            if (forward and index < cellCount(p)) {
                self.path.indexes[level] = index + 1;
                try self.descendEdge(level + 1, branchChild(p, index + 1), .first);
                return true;
            }
            if (!forward and index > 0) {
                self.path.indexes[level] = index - 1;
                try self.descendEdge(level + 1, branchChild(p, index - 1), .last);
                return true;
            }
        }
        return false;
    }

    fn current(self: *Cursor) api.Entry {
        const p = self.leafPayload();
        const key = leafKey(p, self.index);
        // Only write transactions change the tree under a cursor, so only
        // they need the key saved for a re-seek.
        if (self.txn.write) {
            @memcpy(self.key_buf[0..key.len], key);
            self.key_len = key.len;
        }
        self.state = .positioned;
        self.version = self.txn.version;
        return .{ .key = key, .value = leafValue(p, self.index) };
    }

    fn finishMove(self: *Cursor) void {
        self.state = .done;
    }

    /// From the current index, the first entry at or after it.
    fn settleForward(self: *Cursor) !?api.Entry {
        while (self.index >= cellCount(self.leafPayload())) {
            if (!try self.stepLeaf(true)) {
                self.finishMove();
                return null;
            }
        }
        return self.current();
    }

    /// The entry just before the current index.
    fn settleBackward(self: *Cursor) !?api.Entry {
        while (self.index == 0) {
            if (!try self.stepLeaf(false)) {
                self.finishMove();
                return null;
            }
        }
        self.index -= 1;
        return self.current();
    }

    fn seekRaw(self: *Cursor, key: []const u8) !void {
        const number = try self.txn.descend(key, &self.path);
        try self.setLeaf(number);
        self.index = leafLowerBound(self.leafPayload(), key).index;
    }

    fn wrap(result: anyerror!?api.Entry) api.Error!?api.Entry {
        return result catch |err| mapError(err);
    }

    pub fn first(self: *Cursor) api.Error!?api.Entry {
        return wrap(self.firstInner());
    }
    fn firstInner(self: *Cursor) !?api.Entry {
        try self.descendEdge(0, self.txn.root, .first);
        return self.settleForward();
    }

    pub fn last(self: *Cursor) api.Error!?api.Entry {
        return wrap(self.lastInner());
    }
    fn lastInner(self: *Cursor) !?api.Entry {
        try self.descendEdge(0, self.txn.root, .last);
        return self.settleBackward();
    }

    pub fn seek(self: *Cursor, key: []const u8) api.Error!?api.Entry {
        return wrap(self.seekInner(key));
    }
    fn seekInner(self: *Cursor, key: []const u8) !?api.Entry {
        try self.seekRaw(key);
        return self.settleForward();
    }

    pub fn next(self: *Cursor) api.Error!?api.Entry {
        return wrap(self.nextInner());
    }
    fn nextInner(self: *Cursor) !?api.Entry {
        switch (self.state) {
            .fresh => return self.firstInner(),
            .done => return null,
            .positioned => {},
        }
        if (self.version != self.txn.version) {
            // The tree changed under the cursor: find our key again.
            var saved: [api.max_key_len]u8 = undefined;
            const len = self.key_len;
            @memcpy(saved[0..len], self.key_buf[0..len]);
            try self.seekRaw(saved[0..len]);
            const p = self.leafPayload();
            if (self.index < cellCount(p) and order(leafKey(p, self.index), saved[0..len]) == .eq) self.index += 1;
            return self.settleForward();
        }
        self.index += 1;
        return self.settleForward();
    }

    pub fn prev(self: *Cursor) api.Error!?api.Entry {
        return wrap(self.prevInner());
    }
    fn prevInner(self: *Cursor) !?api.Entry {
        switch (self.state) {
            .fresh => return self.lastInner(),
            .done => return null,
            .positioned => {},
        }
        if (self.version != self.txn.version) {
            var saved: [api.max_key_len]u8 = undefined;
            const len = self.key_len;
            @memcpy(saved[0..len], self.key_buf[0..len]);
            try self.seekRaw(saved[0..len]);
        }
        return self.settleBackward();
    }

    pub fn close(self: *Cursor) void {
        self.releaseLeaf();
        const txn = self.txn;
        var link = &txn.open_cursors;
        while (link.* != self) link = &link.*.?.next_open;
        link.* = self.next_open;
        txn.cursors -= 1;
        txn.store.allocator.destroy(self);
    }
};

test "node insert, remove and compaction keep order" {
    var buf: [512]u8 = undefined;
    var scratch: [512]u8 = undefined;
    const p = buf[0..];
    initNode(p);
    leafInsert(p, 0, "b", "2");
    leafInsert(p, 0, "a", "1");
    leafInsert(p, 2, "c", "3");
    try std.testing.expectEqualStrings("b", leafKey(p, 1));
    removeCell(p, 1, leafCellLen(p, 1));
    const before = freeSpace(p);
    compact(p, &scratch, true);
    try std.testing.expect(freeSpace(p) > before);
    try std.testing.expectEqualStrings("c", leafKey(p, 1));
    try std.testing.expectEqualStrings("3", leafValue(p, 1));
}

test "word-at-a-time order matches bytewise order" {
    const cases = [_][2][]const u8{
        .{ "abcdefgh1", "abcdefgh2" }, .{ "abc", "abcd" }, .{ "", "a" }, .{ "zzzzzzzzzz", "zzzzzzzzza" },
    };
    for (cases) |c| try std.testing.expectEqual(std.mem.order(u8, c[0], c[1]), order(c[0], c[1]));
}

// --- reopen and crash tests ----------------------------------------------

const test_tmp_prefix = ".zig-cache/tmp/";
const test_db_name = "/db";
const test_path_len = 256;
/// XORed into one payload byte to garble a page on disk.
const garble_mask: u8 = 0xff;
/// Bytes cut from the end of the log to tear its last frame, as a power
/// loss during the last write would.
const torn_tail_bytes = 100;

const TestDb = struct {
    tmp: std.testing.TmpDir,
    path_buf: [test_path_len]u8 = undefined,
    path_len: usize = 0,
    wal_buf: [test_path_len]u8 = undefined,
    wal_len: usize = 0,

    fn init() TestDb {
        var db: TestDb = .{ .tmp = std.testing.tmpDir(.{}) };
        const written = std.fmt.bufPrint(&db.path_buf, test_tmp_prefix ++ "{s}" ++ test_db_name ++ "\x00", .{&db.tmp.sub_path}) catch unreachable;
        db.path_len = written.len - 1;
        const wal_written = std.fmt.bufPrint(&db.wal_buf, "{s}" ++ wal_suffix, .{db.path_buf[0..db.path_len]}) catch unreachable;
        db.wal_len = wal_written.len;
        return db;
    }

    fn deinit(self: *TestDb) void {
        self.tmp.cleanup();
    }

    fn dbPath(self: *const TestDb) [:0]const u8 {
        return self.path_buf[0..self.path_len :0];
    }

    fn walPath(self: *const TestDb) []const u8 {
        return self.wal_buf[0..self.wal_len];
    }

    fn open(self: *const TestDb) api.Error!*Store {
        return Store.open(.{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .path = self.dbPath(),
            .engine = .zid,
            .durability = .full,
            .mmap_reads = false,
        });
    }
};

/// Reads a whole file without taking the database lock (the store may hold it).
fn readWholeFile(sub_path: []const u8) ![]u8 {
    var file = try vfs.OsFile.open(std.testing.io, std.Io.Dir.cwd(), sub_path, .{ .mode = .open_existing, .lock = false });
    defer file.close();
    const len: usize = @intCast(try file.file().length());
    const bytes = try std.testing.allocator.alloc(u8, len);
    errdefer std.testing.allocator.free(bytes);
    try file.file().readExactAt(bytes, 0);
    return bytes;
}

/// Replaces a whole file's contents.
fn writeWholeFile(sub_path: []const u8, bytes: []const u8) !void {
    var file = try vfs.OsFile.open(std.testing.io, std.Io.Dir.cwd(), sub_path, .{ .mode = .open_existing, .lock = false });
    defer file.close();
    try file.file().setLength(bytes.len);
    try file.file().writeAt(bytes, 0);
}

/// Forwards to another file; every sync fails while `fail_sync` is set.
const FailingSyncFile = struct {
    inner: vfs.File,
    fail_sync: bool = false,

    const vtable: vfs.File.VTable = .{ .readAt = readAt, .writeAt = writeAt, .sync = sync, .length = length, .setLength = setLength, .random = random };

    fn file(self: *FailingSyncFile) vfs.File {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn from(ptr: *anyopaque) *FailingSyncFile {
        return @ptrCast(@alignCast(ptr));
    }
    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) vfs.Error!usize {
        return from(ptr).inner.readAt(buffer, offset);
    }
    fn writeAt(ptr: *anyopaque, bytes: []const u8, offset: u64) vfs.Error!void {
        return from(ptr).inner.writeAt(bytes, offset);
    }
    fn sync(ptr: *anyopaque) vfs.Error!void {
        if (from(ptr).fail_sync) return error.InputOutput;
        return from(ptr).inner.sync();
    }
    fn length(ptr: *anyopaque) vfs.Error!u64 {
        return from(ptr).inner.length();
    }
    fn setLength(ptr: *anyopaque, new_length: u64) vfs.Error!void {
        return from(ptr).inner.setLength(new_length);
    }
    fn random(ptr: *anyopaque, buffer: []u8) void {
        from(ptr).inner.random(buffer);
    }
};

test "a commit whose sync fails leaves earlier keys readable" {
    const keys_per_txn = 30;
    const value: [100]u8 = @splat('v');
    const key_len = 3;
    var key: [key_len]u8 = undefined;

    var db = TestDb.init();
    defer db.deinit();
    const store = try db.open();
    defer store.close();
    var failing: FailingSyncFile = .{ .inner = store.pager.wal.file };
    store.pager.wal.file = failing.file();

    var txn = try store.begin(.write);
    for (0..keys_per_txn) |i| try txn.put(try std.fmt.bufPrint(&key, "k{d:0>2}", .{i}), &value);
    try txn.commit();

    // Keys below the existing ones split the root leaf; the log sync fails
    // after the commit frame is written, so the pager keeps the transaction.
    txn = try store.begin(.write);
    for (0..keys_per_txn) |i| try txn.put(try std.fmt.bufPrint(&key, "a{d:0>2}", .{i}), &value);
    failing.fail_sync = true;
    try std.testing.expectError(error.StorageFailure, txn.commit());
    failing.fail_sync = false;

    txn = try store.begin(.read);
    defer txn.abort();
    for (0..keys_per_txn) |i| {
        try std.testing.expect(try txn.get(try std.fmt.bufPrint(&key, "k{d:0>2}", .{i})) != null);
        try std.testing.expect(try txn.get(try std.fmt.bufPrint(&key, "a{d:0>2}", .{i})) != null);
    }
}

test "a put that fails half-way cannot be committed" {
    // Large values: most splits are of leaves only.
    try failedPutTest(8, 40);
    // Long keys: few fit in a branch, so splits go on above the leaf.
    try failedPutTest(100, 8);
}

/// Lets a log write fail in the middle of random puts, once per fault point,
/// and checks that a put that had begun to change the tree spoils its
/// transaction, and nothing else.
fn failedPutTest(comptime key_len: usize, comptime value_len: usize) !void {
    const committed_keys = 300;
    const fault_points = 40;
    const max_puts = 2000;
    const value: [value_len]u8 = @splat('v');
    const makeKey = struct {
        /// Scattered keys, so puts land in full leaves all over the tree.
        fn f(buffer: *[key_len]u8, i: usize) []const u8 {
            buffer.* = @splat('k');
            std.mem.writeInt(u64, buffer[0..@sizeOf(u64)], std.hash.int(@as(u64, i)), .big);
            return buffer;
        }
    }.f;
    var key: [key_len]u8 = undefined;
    var refused: usize = 0;
    for (0..fault_points) |fault_point| {
        var main = vfs.MemFile.init(std.testing.allocator);
        defer main.deinit();
        var log = vfs.MemFile.init(std.testing.allocator);
        defer log.deinit();
        const store = try Store.openFiles(.{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .path = "",
            .engine = .zid,
            .page_size = format.min_page_size,
            .cache_pages = 8,
            .autocheckpoint_frames = 0,
        }, main.file(), log.file());
        defer store.close();
        // A different number of keys moves the failing write to another step.
        const before = committed_keys + fault_point;
        var txn = try store.begin(.write);
        for (0..before) |i| try txn.put(makeKey(&key, i), &value);
        try txn.commit();

        txn = try store.begin(.write);
        log.faults.fail_writes_after = log.stats.writes;
        const failed_at = for (before..before + max_puts) |i| {
            txn.put(makeKey(&key, i), &value) catch break i;
        } else return error.TestUnexpectedResult;
        log.faults = .{};
        const broken = txn.broken;
        if (broken) {
            refused += 1;
            // Nothing of the half-changed tree can be read or kept.
            try std.testing.expectError(error.StorageFailure, txn.get(makeKey(&key, 0)));
            try std.testing.expectError(error.StorageFailure, txn.put(makeKey(&key, failed_at), &value));
            try std.testing.expectError(error.StorageFailure, txn.delete(makeKey(&key, 0)));
            try std.testing.expectError(error.StorageFailure, txn.checkIntegrity(std.testing.allocator));
            try std.testing.expectError(error.StorageFailure, txn.commit());
        } else {
            // It failed before it changed anything: the rest is still good.
            try txn.commit();
        }
        txn = try store.begin(.read);
        defer txn.abort();
        const kept = if (broken) before else failed_at;
        try std.testing.expectEqual(@as(u64, kept), (try txn.checkStructure(std.testing.allocator)).entries);
        for (0..kept) |i| try std.testing.expect(try txn.get(makeKey(&key, i)) != null);
    }
    try std.testing.expect(refused > 0);
}

test "reopen refuses a meta page with an unknown version" {
    var db = TestDb.init();
    defer db.deinit();
    {
        const store = try db.open();
        defer store.close();
        var meta = try store.pager.get(meta_page);
        wr32(meta.payload(), meta_version_offset, meta_version + 1);
        meta.markDirty();
        meta.release();
        try store.pager.commit();
    }
    try std.testing.expectError(error.Corrupt, db.open());
}

test "reopen refuses a meta page with an unknown magic" {
    var db = TestDb.init();
    defer db.deinit();
    {
        const store = try db.open();
        defer store.close();
        var meta = try store.pager.get(meta_page);
        wr32(meta.payload(), meta_magic_offset, ~meta_magic);
        meta.markDirty();
        meta.release();
        try store.pager.commit();
    }
    try std.testing.expectError(error.Corrupt, db.open());
}

test "reopen refuses a garbled meta page" {
    var db = TestDb.init();
    defer db.deinit();
    var page_size: usize = 0;
    {
        const store = try db.open();
        page_size = store.pager.pageSize();
        store.close();
    }
    const bytes = try readWholeFile(db.dbPath());
    defer std.testing.allocator.free(bytes);
    bytes[meta_page * page_size + format.PageHeader.size] ^= garble_mask;
    try writeWholeFile(db.dbPath(), bytes);
    try std.testing.expectError(error.Corrupt, db.open());
}

test "a torn log tail after a crash keeps every earlier commit" {
    var db = TestDb.init();
    defer db.deinit();
    var main_snapshot: []u8 = &.{};
    var wal_snapshot: []u8 = &.{};
    defer std.testing.allocator.free(main_snapshot);
    defer std.testing.allocator.free(wal_snapshot);
    {
        const store = try db.open();
        defer store.close();
        var txn = try store.begin(.write);
        try txn.put("first", "1");
        try txn.commit();
        txn = try store.begin(.write);
        try txn.put("second", "2");
        try txn.commit();
        // A crash now: the files as they are, before close checkpoints the log.
        main_snapshot = try readWholeFile(db.dbPath());
        wal_snapshot = try readWholeFile(db.walPath());
    }
    try std.testing.expect(wal_snapshot.len > torn_tail_bytes);
    try writeWholeFile(db.dbPath(), main_snapshot);
    try writeWholeFile(db.walPath(), wal_snapshot[0 .. wal_snapshot.len - torn_tail_bytes]);
    {
        const store = try db.open();
        defer store.close();
        var txn = try store.begin(.read);
        try std.testing.expectEqualStrings("1", (try txn.get("first")).?);
        // The second transaction's commit frame was torn: it is gone as a whole.
        try std.testing.expectEqual(null, try txn.get("second"));
        try std.testing.expectEqual(@as(u64, 1), (try txn.checkStructure(std.testing.allocator)).entries);
        txn.abort();
        txn = try store.begin(.write);
        try txn.put("third", "3");
        try txn.commit();
    }
    const store = try db.open();
    defer store.close();
    var txn = try store.begin(.read);
    defer txn.abort();
    try std.testing.expectEqualStrings("1", (try txn.get("first")).?);
    try std.testing.expectEqual(null, try txn.get("second"));
    try std.testing.expectEqualStrings("3", (try txn.get("third")).?);
    try std.testing.expectEqual(@as(u64, 2), (try txn.checkStructure(std.testing.allocator)).entries);
}

test "branch split handles mixed long and short keys without overflowing the page" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .durability = .off,
        .page_size = format.min_page_size,
        .cache_pages = 64,
        .mmap_reads = false,
    });
    defer store.close();

    var txn = try store.begin(.write);
    var short_key: [4]u8 = undefined;
    var short_val: [120]u8 = @splat('v');
    for (0..60) |i| {
        _ = std.fmt.bufPrint(&short_key, "z{d:0>3}", .{i}) catch unreachable;
        try txn.put(&short_key, &short_val);
    }
    var long_key: [110]u8 = @splat('a');
    for (0..25) |i| {
        _ = std.fmt.bufPrint(long_key[1..5], "{d:0>4}", .{i}) catch unreachable;
        try txn.put(&long_key, "x");
    }
    try txn.commit();

    var rtxn = try store.begin(.read);
    defer rtxn.abort();
    for (0..60) |i| {
        _ = std.fmt.bufPrint(&short_key, "z{d:0>3}", .{i}) catch unreachable;
        try std.testing.expectEqualSlices(u8, &short_val, (try rtxn.get(&short_key)).?);
    }
    for (0..25) |i| {
        _ = std.fmt.bufPrint(long_key[1..5], "{d:0>4}", .{i}) catch unreachable;
        try std.testing.expectEqualStrings("x", (try rtxn.get(&long_key)).?);
    }
}

test "multi-level split succeeds with minimum page cache capacity" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .durability = .off,
        .page_size = format.min_page_size,
        .cache_pages = 8,
        .mmap_reads = false,
    });
    defer store.close();

    var txn = try store.begin(.write);
    // 120-byte keys fit at most 3 per 512-byte branch, so reverse inserts quickly reach
    // height >= 5 and cascade a split across 4+ levels (>8 pages if kept pinned).
    var key: [120]u8 = @splat('k');
    var val: [20]u8 = @splat('v');
    for (0..600) |i| {
        const rev = 599 - i;
        _ = std.fmt.bufPrint(key[0..6], "{d:0>6}", .{rev}) catch unreachable;
        try txn.put(&key, &val);
    }
    try std.testing.expect(txn.height >= 5);
    try txn.commit();
}

test "reopen refuses a meta page with an out-of-range root page" {
    var db = TestDb.init();
    defer db.deinit();
    {
        const store = try db.open();
        defer store.close();
        var meta = try store.pager.get(meta_page);
        wr32(meta.payload(), meta_root_offset, 999);
        meta.markDirty();
        meta.release();
        try store.pager.commit();
    }
    try std.testing.expectError(error.Corrupt, db.open());
}

test "reopen ignores an invalid page size meant for a new database" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try db.open();
    store.close();

    const invalid_page_size = format.min_page_size + 1;
    const reopened = try Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .durability = .off,
        .mmap_reads = false,
        .page_size = invalid_page_size,
    });
    reopened.close();
}

/// Walks the whole tree and checks what a merge could break: keys in order
/// and between the separators above them, leaves at one depth, no empty
/// leaf, and every page of the file either in the tree or free.
const TreeCheck = struct {
    txn: *Txn,
    pages: u64 = 0,
    entries: u64 = 0,

    fn run(txn: *Txn) !void {
        var check: TreeCheck = .{ .txn = txn };
        try check.node(txn.root, 0, null, null);
        try std.testing.expectEqual(txn.count, check.entries);
        // The header page and the meta page are neither.
        const p = txn.pager();
        try std.testing.expectEqual(p.pageCount() - meta_page - 1, check.pages + p.freePageCount());
    }

    fn node(self: *TreeCheck, number: PageNumber, level: usize, low: ?[]const u8, high: ?[]const u8) !void {
        self.pages += 1;
        const is_leaf = level + 1 == self.txn.height;
        // A copy, so a deep tree does not pin more pages than the cache has.
        const p = blk: {
            var page = try self.txn.pager().get(number);
            defer page.release();
            try std.testing.expectEqual(if (is_leaf) leaf_page_type else branch_page_type, page.pageType());
            break :blk try std.testing.allocator.dupe(u8, page.payload());
        };
        defer std.testing.allocator.free(p);
        const n = cellCount(p);
        var used: usize = n * slot_size;
        for (0..n) |i| {
            const key = if (is_leaf) leafKey(p, i) else branchKey(p, i);
            used += if (is_leaf) leafCellLen(p, i) else branch_cell_header + key.len;
            const previous = if (i == 0) low else if (is_leaf) leafKey(p, i - 1) else branchKey(p, i - 1);
            // Only the first key of a node may equal the separator to its left.
            if (previous) |bound| try std.testing.expect(order(bound, key) == .lt or (i == 0 and order(bound, key) == .eq));
            if (high) |bound| try std.testing.expectEqual(.lt, order(key, bound));
        }
        try std.testing.expectEqual(used, usedSpace(p));
        if (is_leaf) {
            self.entries += n;
            try std.testing.expect(n > 0 or level == 0);
            return;
        }
        for (0..n + 1) |i| {
            try self.node(branchChild(p, i), level + 1, if (i == 0) low else branchKey(p, i - 1), if (i == n) high else branchKey(p, i));
        }
    }
};

fn openSmall(db: *const TestDb, cache_pages: u32) !*Store {
    return Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .durability = .off,
        .page_size = format.min_page_size,
        .cache_pages = cache_pages,
        .mmap_reads = false,
    });
}

const max_model_key = 100;
/// In the merge model: a key that is not in the store.
const no_value = std.math.maxInt(usize);

/// Key `i` of the merge model. Keys of very different lengths make branches
/// whose merge depends on the sizes, not on the number of cells.
fn modelKey(i: usize, buffer: *[max_model_key]u8) []const u8 {
    const long_one_in = 3;
    const len: usize = if (i % long_one_in == 0) max_model_key else 8;
    @memset(buffer, 'k');
    _ = std.fmt.bufPrint(buffer, "{d:0>6}", .{i}) catch unreachable;
    return buffer[0..len];
}

/// Random puts and deletes, first mostly puts, then mostly deletes, with
/// the whole tree checked again and again, and cursors open part of the time.
fn mergeModel(seed: u64, cache_pages: u32) !void {
    const key_space = 900;
    const operations = 6000;
    const check_every = 97;
    const commit_every = 701;

    var db = TestDb.init();
    defer db.deinit();
    const store = try openSmall(&db, cache_pages);
    defer store.close();
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    // Length of the value each key holds.
    var model: [key_space]usize = @splat(no_value);
    const value: [40]u8 = @splat('v');
    var key_buf: [max_model_key]u8 = undefined;

    var txn = try store.begin(.write);
    errdefer txn.abort();
    for (0..operations) |step| {
        const put_percent: u8 = if (step < operations / 2) 75 else 15;
        const i = random.uintLessThan(usize, key_space);
        const key = modelKey(i, &key_buf);
        if (random.uintLessThan(u8, 100) < put_percent) {
            const len = random.uintAtMost(usize, value.len);
            try txn.put(key, value[0..len]);
            model[i] = len;
        } else {
            // Two cursors stand on the key as it goes.
            const cursor_a = try txn.cursor();
            defer cursor_a.close();
            const cursor_b = try txn.cursor();
            defer cursor_b.close();
            const at = nearestKey(&model, i, .right);
            for ([_]*Cursor{ cursor_a, cursor_b }) |c| try expectModelKey(at, try c.seek(key));
            try std.testing.expectEqual(model[i] != no_value, try txn.delete(key));
            model[i] = no_value;
            if (at) |j| {
                try expectModelKey(if (j + 1 < key_space) nearestKey(&model, j + 1, .right) else null, try cursor_a.next());
                try expectModelKey(if (j > 0) nearestKey(&model, j - 1, .left) else null, try cursor_b.prev());
            }
        }
        if (step % check_every == 0) try TreeCheck.run(txn);
        if (step % commit_every == 0) {
            try txn.commit();
            txn = try store.begin(.write);
        }
    }
    try TreeCheck.run(txn);
    for (model, 0..) |len, i| {
        const found = try txn.get(modelKey(i, &key_buf));
        try std.testing.expectEqual(if (len == no_value) null else len, if (found) |v| v.len else null);
    }
    // Then everything goes, in key order.
    for (0..key_space) |i| _ = try txn.delete(modelKey(i, &key_buf));
    try TreeCheck.run(txn);
    try std.testing.expectEqual(@as(u32, 1), txn.height);
    try txn.commit();
    try store.pager.checkpoint();
    try expectWritable(store);
}

/// The model key at `i`, or the nearest one on one side of it.
fn nearestKey(model: []const usize, i: usize, side: enum { left, right }) ?usize {
    if (side == .right) return for (model[i..], i..) |len, j| {
        if (len != no_value) break j;
    } else null;
    return std.mem.findLastNone(usize, model[0 .. i + 1], &.{no_value});
}

fn expectModelKey(expected: ?usize, entry: ?api.Entry) !void {
    var key_buf: [max_model_key]u8 = undefined;
    const i = expected orelse return std.testing.expectEqual(null, entry);
    try std.testing.expectEqualStrings(modelKey(i, &key_buf), (entry orelse return error.TestUnexpectedResult).key);
}

test "random puts and deletes keep every page in the tree or on the freelist" {
    for (0..4) |seed| {
        try mergeModel(seed, 64);
        // The smallest cache: no step may need many pages at once.
        try mergeModel(seed, 8);
    }
}

test "deletes give space back to the file system" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try openSmall(&db, 64);
    defer store.close();
    const key_count = 5000;
    const keep_one_in = 50;
    var key_buf: [max_model_key]u8 = undefined;
    var txn = try store.begin(.write);
    for (0..key_count) |i| try txn.put(modelKey(i, &key_buf), "some value");
    try txn.commit();
    try store.pager.checkpoint();
    const full = try store.pager.file.length();

    txn = try store.begin(.write);
    for (0..key_count) |i| {
        if (i % keep_one_in != 0) try std.testing.expect(try txn.delete(modelKey(i, &key_buf)));
    }
    try TreeCheck.run(txn);
    try txn.commit();
    // What is left fits on few pages, even where the file cannot shrink
    // because one of them is at its end.
    const used_pages = store.pager.pageCount() - store.pager.freePageCount();
    try std.testing.expect(used_pages * keep_one_in < store.pager.pageCount() * 6);

    txn = try store.begin(.write);
    // Backwards: the page that stays to the end is then one of the first.
    var i: usize = key_count;
    while (i > 0) {
        i -= keep_one_in;
        try std.testing.expect(try txn.delete(modelKey(i, &key_buf)));
    }
    try TreeCheck.run(txn);
    try txn.commit();
    try store.pager.checkpoint();
    const empty = try store.pager.file.length();
    try std.testing.expect(empty * keep_one_in < full);
    try expectWritable(store);
}

test "a merge keeps the page nearer to the start of the file" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try openSmall(&db, 64);
    defer store.close();
    const key_count = 5000;
    const keep_one_in = 50;
    var key_buf: [max_model_key]u8 = undefined;
    // Random order, so that neighbours in the tree are anywhere in the file.
    var order_of_puts: [key_count]usize = undefined;
    for (&order_of_puts, 0..) |*i, n| i.* = n;
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().shuffle(usize, &order_of_puts);
    var txn = try store.begin(.write);
    for (order_of_puts) |i| try txn.put(modelKey(i, &key_buf), "some value");
    try txn.commit();
    try store.pager.checkpoint();
    const full = try store.pager.file.length();
    txn = try store.begin(.write);
    for (0..key_count) |i| {
        if (i % keep_one_in != 0) _ = try txn.delete(modelKey(i, &key_buf));
    }
    try TreeCheck.run(txn);
    try txn.commit();
    try store.pager.checkpoint();
    try std.testing.expect(try store.pager.file.length() < full / 2);
}

/// Appends keys until the last branch on the lowest branch level has a
/// single child. An append-friendly split makes such a branch.
fn appendUntilOnlyChild(txn: *Txn, first_key: usize) !usize {
    var key_buf: [max_model_key]u8 = undefined;
    var i = first_key;
    while (true) : (i += 1) {
        const key = modelKey(i, &key_buf);
        try txn.put(key, "some value");
        if (txn.height < 3) continue;
        var path: Path = .{};
        _ = try txn.descend(key, &path);
        var branch = try txn.pager().get(path.pages[txn.height - 2]);
        defer branch.release();
        if (cellCount(branch.payload()) == 0) return i;
    }
}

test "an empty leaf that is an only child goes together with its branch" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try openSmall(&db, 64);
    defer store.close();
    var key_buf: [max_model_key]u8 = undefined;
    const txn = try store.begin(.write);
    defer txn.abort();
    const last = try appendUntilOnlyChild(txn, 0);
    try TreeCheck.run(txn);
    // Empty the last leaf: its branch has no other child to keep.
    var i = last;
    const free_before = txn.pager().freePageCount();
    while (txn.pager().freePageCount() == free_before) : (i -= 1) {
        try std.testing.expect(try txn.delete(modelKey(i, &key_buf)));
        try TreeCheck.run(txn);
    }
    while (true) : (i -= 1) {
        try std.testing.expect(try txn.delete(modelKey(i, &key_buf)));
        try TreeCheck.run(txn);
        if (i == 0) break;
    }
    try std.testing.expectEqual(@as(u32, 1), txn.height);
}

test "a neighbour that cannot be read does not fail the delete" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try openSmall(&db, 32);
    defer store.close();
    var key_buf: [16]u8 = undefined;
    const value: [100]u8 = @splat('v');
    const key_count = 12;
    var txn = try store.begin(.write);
    for (0..key_count) |i| try txn.put(try std.fmt.bufPrint(&key_buf, "key-{d:0>4}", .{i}), &value);
    try txn.commit();
    try store.pager.checkpoint();
    const damaged = blk: {
        var root = try store.pager.get(store.root);
        defer root.release();
        break :blk branchChild(root.payload(), 1);
    };
    const offset = @as(u64, damaged) * format.min_page_size + format.PageHeader.size;
    try store.pager.file.writeAt("damage", offset);
    // Only the copy on disk is damaged, so the cached one has to go.
    const cached = store.pager.cache.lookup(damaged);
    if (cached) |frame| store.pager.cache.discard(frame);

    txn = try store.begin(.write);
    const first_leaf_keys = blk: {
        var root = try store.pager.get(store.root);
        defer root.release();
        var first = try store.pager.get(branchChild(root.payload(), 0));
        defer first.release();
        break :blk cellCount(first.payload());
    };
    for (1..first_leaf_keys) |i| {
        try std.testing.expect(try txn.delete(try std.fmt.bufPrint(&key_buf, "key-{d:0>4}", .{i})));
    }
    try txn.commit();
    txn = try store.begin(.read);
    defer txn.abort();
    try std.testing.expectEqualStrings(&value, (try txn.get("key-0000")).?);
    try std.testing.expectError(error.Corrupt, txn.get(try std.fmt.bufPrint(&key_buf, "key-{d:0>4}", .{first_leaf_keys})));
}

test "cursor remains safe after a leaf read error" {
    var db = TestDb.init();
    defer db.deinit();
    const store = try Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .durability = .off,
        .page_size = format.min_page_size,
        .cache_pages = 32,
        .mmap_reads = false,
    });
    defer store.close();

    {
        var txn = try store.begin(.write);
        var key: [16]u8 = undefined;
        var val: [120]u8 = @splat('v');
        for (0..10) |i| {
            _ = std.fmt.bufPrint(&key, "key-{d:0>12}", .{i}) catch unreachable;
            try txn.put(&key, &val);
        }
        try txn.commit();
    }
    try std.testing.expect(store.height >= 2);
    const second_leaf = blk: {
        var root = try store.pager.get(store.root);
        defer root.release();
        break :blk branchChild(root.payload(), 1);
    };
    {
        var leaf = try store.pager.get(second_leaf);
        leaf.bytes()[4] = @backingInt(branch_page_type);
        leaf.markDirty();
        leaf.release();
        try store.pager.commit();
    }

    var txn = try store.begin(.read);
    defer txn.abort();
    const cur = try txn.cursor();
    defer cur.close();
    _ = (try cur.first()).?;
    var saw_corrupt = false;
    while (true) {
        const res = cur.next() catch |err| {
            try std.testing.expectEqual(error.Corrupt, err);
            saw_corrupt = true;
            break;
        };
        if (res == null) break;
    }
    try std.testing.expect(saw_corrupt);
    try std.testing.expectEqual(null, try cur.next());
}

/// Writes a key, then checks that the store reads it back.
fn expectWritable(store: *Store) !void {
    var txn = try store.begin(.write);
    try txn.put("key", "value");
    try txn.commit();
    txn = try store.begin(.read);
    defer txn.abort();
    try std.testing.expectEqualStrings("value", (try txn.get("key")).?);
}

test "an open that failed after creating the file does not block the next one" {
    var db = TestDb.init();
    defer db.deinit();
    // The first open creates the file, then refuses the page size.
    try std.testing.expectError(error.StorageFailure, Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .durability = .off,
        .mmap_reads = false,
        .page_size = format.min_page_size + 1,
    }));
    // The empty file it left behind is a database whose creation did not
    // finish, not a corrupt one.
    const store = try db.open();
    defer store.close();
    try expectWritable(store);
}

test "a database that stopped after its header page is finished by the next open" {
    var db = TestDb.init();
    defer db.deinit();
    {
        // What a process leaves when it stops between Pager.create and the
        // commit of the meta page.
        const cwd = std.Io.Dir.cwd();
        var main = try vfs.OsFile.open(std.testing.io, cwd, db.dbPath(), .{ .mode = .create_new });
        defer main.close();
        var wal = try vfs.OsFile.open(std.testing.io, cwd, db.walPath(), .{ .mode = .open_or_create, .lock = false });
        defer wal.close();
        var pager = try Pager.create(std.testing.allocator, main.file(), wal.file(), .{});
        pager.deinit();
    }
    // Without `create` the file is still refused.
    try std.testing.expectError(error.Corrupt, Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = db.dbPath(),
        .engine = .zid,
        .create = false,
        .mmap_reads = false,
    }));
    {
        const store = try db.open();
        defer store.close();
        try expectWritable(store);
    }
    // The finished database reopens with its key.
    const store = try db.open();
    defer store.close();
    var txn = try store.begin(.read);
    defer txn.abort();
    try std.testing.expectEqualStrings("value", (try txn.get("key")).?);
}
