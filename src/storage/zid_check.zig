//! Structural integrity check of a ZID Engine database.
//!
//! Walks the tree and the freelist of one transaction and verifies:
//!
//! * every page: checksum, page number, type (the pager checks the first
//!   two on reading; a page this process already verified is not hashed
//!   again);
//! * every node: the slots, cells and dead bytes account for the whole cell
//!   area, no two cells overlap, keys and entries respect the size limits;
//! * the tree: keys strictly ascending inside a node and between the
//!   separators above it, every leaf at the same depth, the entry count of
//!   the meta page;
//! * the file: the freelist is a chain of the length in the header, and
//!   every page is reachable exactly once.
//!
//! The node reader here is separate from the one in `zid.zig` on purpose: it
//! trusts nothing on the page, so a damaged node ends in an error, not in a
//! read outside the page.

const std = @import("std");
const api = @import("api.zig");
const zid = @import("zid.zig");
const pager_mod = @import("../pager/pager.zig");
const format = @import("../pager/format.zig");

const Pager = pager_mod.Pager;
const PageNumber = format.PageNumber;

/// What the check found wrong. Each one means the file is corrupt.
pub const Problem = error{
    /// A tree or freelist link points outside the file.
    LinkOutOfRange,
    /// A page is reachable twice, or a link leads back to its own path.
    PageReachedTwice,
    /// A page is neither in the tree nor on the freelist.
    PageUnreachable,
    /// A page has another type than its place in the tree or freelist needs.
    WrongPageType,
    /// The slot array and the cell area overlap, or the header of a node is
    /// not one the engine writes.
    BadNodeHeader,
    /// A cell lies outside the cell area or overlaps another one.
    BadCell,
    /// Live and dead cells do not add up to the cell area.
    BadGarbageCount,
    /// A key is empty or too long, or an entry is over the size limit.
    BadEntrySize,
    /// Keys in a node are not strictly ascending.
    KeysOutOfOrder,
    /// A key is outside the range its parent's separators give the node.
    KeyOutsideSeparators,
    /// The freelist is shorter or longer than the header says.
    BadFreelistLength,
    /// The tree holds another number of entries than the meta page says.
    BadEntryCount,
    /// The tree is higher than the engine allows, or has no level.
    BadHeight,
};

pub const Error = Problem || pager_mod.Error || error{ShortRead};

/// The tree to check, as a transaction sees it.
pub const Tree = struct {
    /// The commit that a read transaction sees; null for the newest state.
    snapshot: ?pager_mod.Snapshot,
    root: PageNumber,
    height: u32,
    entries: u64,
};

pub const Stats = struct {
    entries: u64 = 0,
    leaf_pages: u32 = 0,
    branch_pages: u32 = 0,
    free_pages: u32 = 0,
};

/// True for an error of this module that means damage, as opposed to a
/// failure to read or allocate.
pub fn isProblem(err: anyerror) bool {
    inline for (@typeInfo(Problem).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

/// Checks the whole database behind `pager`. Holds no page between two
/// reads, so it works with the smallest cache; memory use is one page per
/// tree level plus one bit per page.
pub fn check(allocator: std.mem.Allocator, pager: *Pager, tree: Tree) Error!Stats {
    if (tree.height == 0 or tree.height > zid.max_height) return error.BadHeight;
    const page_count = if (tree.snapshot) |snapshot| snapshot.page_count else pager.pageCount();
    const payload_size = pager.pageSize() - format.PageHeader.size;
    const nodes = try allocator.alloc(u8, payload_size * tree.height);
    defer allocator.free(nodes);
    var visited = try std.DynamicBitSetUnmanaged.initEmpty(allocator, page_count);
    defer visited.deinit(allocator);
    visited.set(format.header_page_number);
    visited.set(zid.meta_page);

    var walk: Walk = .{
        .allocator = allocator,
        .pager = pager,
        .snapshot = tree.snapshot,
        .height = tree.height,
        .max_entry = zid.maxEntrySize(pager.pageSize()),
        .payload_size = payload_size,
        .nodes = nodes,
        .visited = &visited,
    };
    defer walk.cells.deinit(allocator);
    try walk.node(tree.root, 0, null, null);
    try walk.freelist();
    if (visited.count() != page_count) return error.PageUnreachable;
    if (walk.stats.entries != tree.entries) return error.BadEntryCount;
    return walk.stats;
}

const Cell = struct {
    offset: usize,
    len: usize,

    fn before(_: void, a: Cell, b: Cell) bool {
        return a.offset < b.offset;
    }
};

const Walk = struct {
    allocator: std.mem.Allocator,
    pager: *Pager,
    snapshot: ?pager_mod.Snapshot,
    height: u32,
    max_entry: usize,
    payload_size: usize,
    /// One node copy per level: separators passed down point into it.
    nodes: []u8,
    visited: *std.DynamicBitSetUnmanaged,
    cells: std.ArrayList(Cell) = .empty,
    stats: Stats = .{},

    fn visit(self: *Walk, number: PageNumber) Problem!void {
        if (number >= self.visited.bit_length) return error.LinkOutOfRange;
        if (self.visited.isSet(number)) return error.PageReachedTwice;
        self.visited.set(number);
    }

    /// Checks the node on `number` and everything below it. Its keys must be
    /// in [lower, upper); null means no bound.
    fn node(self: *Walk, number: PageNumber, level: usize, lower: ?[]const u8, upper: ?[]const u8) Error!void {
        try self.visit(number);
        const is_leaf = level + 1 == self.height;
        const p = self.nodes[level * self.payload_size ..][0..self.payload_size];
        {
            var page = try self.fetch(number);
            defer page.release();
            const expected = if (is_leaf) zid.leaf_page_type else zid.branch_page_type;
            if (page.pageType() != expected) return error.WrongPageType;
            @memcpy(p, page.payload());
        }
        const count = try self.nodeCells(p, is_leaf);

        var previous = lower;
        for (0..count) |i| {
            const key = cellKey(p, i, is_leaf);
            if (previous) |bound| {
                const order = std.mem.order(u8, bound, key);
                // The lower separator may equal the first key of a leaf (and
                // of a branch: a separator is a copy of a leaf's key).
                if (i == 0 and order == .gt) return error.KeyOutsideSeparators;
                if (i > 0 and order != .lt) return error.KeysOutOfOrder;
            }
            if (upper) |bound| {
                if (std.mem.order(u8, key, bound) != .lt) return error.KeyOutsideSeparators;
            }
            previous = key;
        }

        if (is_leaf) {
            self.stats.leaf_pages += 1;
            self.stats.entries += count;
            return;
        }
        self.stats.branch_pages += 1;
        // A branch without keys is legal: an append-friendly split leaves
        // the new right branch with its leftmost child only.
        for (0..count + 1) |i| {
            const child = if (i == 0) read32(p, zid.child_offset) else read32(p, slot(p, i - 1) + zid.branch_child_in_cell);
            const child_lower = if (i == 0) lower else cellKey(p, i - 1, false);
            const child_upper = if (i == count) upper else cellKey(p, i, false);
            try self.node(child, level + 1, child_lower, child_upper);
        }
    }

    /// Checks the node header and the cell area; returns the cell count.
    /// After it, every slot and cell can be read without further checks.
    fn nodeCells(self: *Walk, p: []const u8, is_leaf: bool) Error!usize {
        const count = read16(p, zid.count_offset);
        const cell_start = read16(p, zid.cell_start_offset);
        const slots_end = zid.node_header_size + zid.slot_size * count;
        if (slots_end > cell_start or cell_start > p.len) return error.BadNodeHeader;
        if (read16(p, zid.reserved_offset) != 0) return error.BadNodeHeader;
        if (is_leaf and read32(p, zid.child_offset) != 0) return error.BadNodeHeader;

        const cell_header: usize = if (is_leaf) zid.leaf_cell_header else zid.branch_cell_header;
        self.cells.clearRetainingCapacity();
        try self.cells.ensureTotalCapacity(self.allocator, count);
        var live: usize = 0;
        for (0..count) |i| {
            const offset = slot(p, i);
            if (offset < cell_start or offset + cell_header > p.len) return error.BadCell;
            const key_len = read16(p, offset);
            const value_len = if (is_leaf) read16(p, offset + zid.leaf_value_len_in_cell) else 0;
            const len = cell_header + key_len + value_len;
            if (offset + len > p.len) return error.BadCell;
            if (key_len == 0 or key_len > api.max_key_len or key_len + value_len > self.max_entry) return error.BadEntrySize;
            self.cells.appendAssumeCapacity(.{ .offset = offset, .len = len });
            live += len;
        }
        std.mem.sort(Cell, self.cells.items, {}, Cell.before);
        for (1..@max(count, 1)) |i| {
            const left = self.cells.items[i - 1];
            if (left.offset + left.len > self.cells.items[i].offset) return error.BadCell;
        }
        if (live + read16(p, zid.garbage_offset) != p.len - cell_start) return error.BadGarbageCount;
        return count;
    }

    fn fetch(self: *Walk, number: PageNumber) Error!pager_mod.Page {
        return if (self.snapshot) |snapshot| self.pager.getSnapshot(snapshot, number) else self.pager.get(number);
    }

    fn freelist(self: *Walk) Error!void {
        var number = if (self.snapshot) |snapshot| snapshot.freelist_head else self.pager.header.freelist_head;
        const expected = if (self.snapshot) |snapshot| snapshot.freelist_count else self.pager.freePageCount();
        while (number != format.null_page) {
            try self.visit(number);
            var page = try self.fetch(number);
            defer page.release();
            if (page.pageType() != .freelist) return error.WrongPageType;
            self.stats.free_pages += 1;
            number = format.FreelistPage.next(page.bytes());
        }
        if (self.stats.free_pages != expected) return error.BadFreelistLength;
    }
};

fn read16(p: []const u8, offset: usize) usize {
    return std.mem.readInt(u16, p[offset..][0..2], .little);
}
fn read32(p: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, p[offset..][0..4], .little);
}
fn slot(p: []const u8, i: usize) usize {
    return read16(p, zid.node_header_size + zid.slot_size * i);
}
fn cellKey(p: []const u8, i: usize, is_leaf: bool) []const u8 {
    const offset = slot(p, i);
    const header: usize = if (is_leaf) zid.leaf_cell_header else zid.branch_cell_header;
    return p[offset + header ..][0..read16(p, offset)];
}

// --- tests ---------------------------------------------------------------

const testing = std.testing;
const vfs = @import("../os/vfs.zig");

/// A committed tree of three levels with a freelist, in memory. Each test
/// damages one thing and expects the check to name it.
const Damaged = struct {
    main: vfs.MemFile,
    log: vfs.MemFile,
    store: *zid.Store,

    const keys = 100;
    const free_pages = 3;

    fn init(self: *Damaged) !void {
        self.main = vfs.MemFile.init(testing.allocator);
        self.log = vfs.MemFile.init(testing.allocator);
        self.store = try zid.Store.openFiles(.{
            .allocator = testing.allocator,
            .io = testing.io,
            .path = "",
            .engine = .zid,
            .page_size = format.min_page_size,
        }, self.main.file(), self.log.file());
        const txn = try self.store.begin(.write);
        const value: [40]u8 = @splat('v');
        var key: [60]u8 = @splat('k');
        for (0..keys) |i| {
            std.mem.writeInt(u64, key[0..8], i, .big);
            try txn.put(&key, &value);
        }
        std.mem.writeInt(u64, key[0..8], 1, .big);
        _ = try txn.delete(&key);
        try txn.commit();
        const pager = &self.store.pager;
        var pages: [free_pages]PageNumber = undefined;
        for (&pages) |*number| {
            var page = try pager.allocate(zid.leaf_page_type);
            number.* = page.number;
            page.release();
        }
        for (pages) |number| try pager.free(number);
        try pager.commit();
    }

    fn deinit(self: *Damaged) void {
        self.store.close();
        self.main.deinit();
        self.log.deinit();
    }

    fn check(self: *Damaged) Error!Stats {
        const txn = self.store.begin(.read) catch return error.OutOfMemory;
        defer txn.abort();
        return txn.checkStructure(testing.allocator);
    }

    /// The first child of the root, then of that branch: a leaf.
    fn firstLeaf(self: *Damaged) !PageNumber {
        var number = self.store.root;
        for (1..self.store.height) |_| {
            var page = try self.store.pager.get(number);
            defer page.release();
            number = read32(page.payload(), zid.child_offset);
        }
        return number;
    }

    fn write16(self: *Damaged, number: PageNumber, offset: usize, value: usize) !void {
        var page = try self.store.pager.get(number);
        defer page.release();
        std.mem.writeInt(u16, page.payload()[offset..][0..2], @intCast(value), .little);
        page.markDirty();
    }

    fn write32(self: *Damaged, number: PageNumber, offset: usize, value: u32) !void {
        var page = try self.store.pager.get(number);
        defer page.release();
        std.mem.writeInt(u32, page.payload()[offset..][0..4], value, .little);
        page.markDirty();
    }
};

fn expectProblem(expected: Problem, damage: *const fn (db: *Damaged) anyerror!void) !void {
    var db: Damaged = undefined;
    try db.init();
    defer db.deinit();
    const stats = try db.check();
    try testing.expectEqual(@as(u64, Damaged.keys - 1), stats.entries);
    try testing.expectEqual(@as(u32, Damaged.free_pages), stats.free_pages);
    try testing.expect(db.store.height >= 3);
    try damage(&db);
    try db.store.pager.commit();
    try testing.expectError(expected, db.check());
    // The storage interface reports every problem as damage.
    const txn = try db.store.begin(.read);
    defer txn.abort();
    try testing.expectError(error.Corrupt, txn.checkIntegrity(testing.allocator));
}

test "the check names what is wrong with a leaf" {
    try expectProblem(error.KeysOutOfOrder, struct {
        fn damage(db: *Damaged) !void {
            // Swap the first two slots.
            const leaf = try db.firstLeaf();
            var page = try db.store.pager.get(leaf);
            const first = slot(page.payload(), 0);
            const second = slot(page.payload(), 1);
            page.release();
            try db.write16(leaf, zid.node_header_size, second);
            try db.write16(leaf, zid.node_header_size + zid.slot_size, first);
        }
    }.damage);
    try expectProblem(error.BadCell, struct {
        fn damage(db: *Damaged) !void {
            // Two slots with the same cell.
            const leaf = try db.firstLeaf();
            var page = try db.store.pager.get(leaf);
            const first = slot(page.payload(), 0);
            page.release();
            try db.write16(leaf, zid.node_header_size + zid.slot_size, first);
        }
    }.damage);
    try expectProblem(error.BadCell, struct {
        fn damage(db: *Damaged) !void {
            try db.write16(try db.firstLeaf(), zid.node_header_size, format.min_page_size);
        }
    }.damage);
    try expectProblem(error.BadGarbageCount, struct {
        fn damage(db: *Damaged) !void {
            try db.write16(try db.firstLeaf(), zid.garbage_offset, 0);
        }
    }.damage);
    try expectProblem(error.BadNodeHeader, struct {
        fn damage(db: *Damaged) !void {
            try db.write16(try db.firstLeaf(), zid.count_offset, std.math.maxInt(u16));
        }
    }.damage);
    try expectProblem(error.BadEntrySize, struct {
        fn damage(db: *Damaged) !void {
            // The first cell gets an empty key and keeps its length.
            const leaf = try db.firstLeaf();
            var page = try db.store.pager.get(leaf);
            const cell = slot(page.payload(), 0);
            const key_len = read16(page.payload(), cell);
            const value_len = read16(page.payload(), cell + zid.leaf_value_len_in_cell);
            page.release();
            try db.write16(leaf, cell, 0);
            try db.write16(leaf, cell + zid.leaf_value_len_in_cell, key_len + value_len);
        }
    }.damage);
}

test "the check names what is wrong with the tree" {
    try expectProblem(error.KeyOutsideSeparators, struct {
        fn damage(db: *Damaged) !void {
            // Raise the first separator of the root by one key: the first
            // key to its right is below it now.
            var page = try db.store.pager.get(db.store.root);
            defer page.release();
            const p = page.payload();
            const cell = slot(p, 0);
            p[cell + zid.branch_cell_header + @sizeOf(u64) - 1] += 1;
            page.markDirty();
        }
    }.damage);
    try expectProblem(error.PageReachedTwice, struct {
        fn damage(db: *Damaged) !void {
            // The leftmost child of the root is the root.
            try db.write32(db.store.root, zid.child_offset, db.store.root);
        }
    }.damage);
    try expectProblem(error.LinkOutOfRange, struct {
        fn damage(db: *Damaged) !void {
            try db.write32(db.store.root, zid.child_offset, db.store.pager.pageCount());
        }
    }.damage);
    try expectProblem(error.WrongPageType, struct {
        fn damage(db: *Damaged) !void {
            // One level too few: a branch where a leaf should be.
            db.store.height -= 1;
        }
    }.damage);
    try expectProblem(error.BadHeight, struct {
        fn damage(db: *Damaged) !void {
            db.store.height = zid.max_height + 1;
        }
    }.damage);
    try expectProblem(error.BadEntryCount, struct {
        fn damage(db: *Damaged) !void {
            db.store.count += 1;
        }
    }.damage);
}

test "the check names what is wrong with the rest of the file" {
    try expectProblem(error.PageUnreachable, struct {
        fn damage(db: *Damaged) !void {
            var page = try db.store.pager.allocate(zid.leaf_page_type);
            page.release();
            page = try db.store.pager.allocate(zid.leaf_page_type);
            page.release();
        }
    }.damage);
    try expectProblem(error.PageReachedTwice, struct {
        fn damage(db: *Damaged) !void {
            // The freelist leads back to its head.
            const head = db.store.pager.header.freelist_head;
            var page = try db.store.pager.get(head);
            defer page.release();
            format.FreelistPage.setNext(page.bytes(), head);
            page.markDirty();
        }
    }.damage);
    try expectProblem(error.BadFreelistLength, struct {
        fn damage(db: *Damaged) !void {
            db.store.pager.header.freelist_count += 1;
            db.store.pager.header_dirty = true;
        }
    }.damage);
    try expectProblem(error.WrongPageType, struct {
        fn damage(db: *Damaged) !void {
            var page = try db.store.pager.get(db.store.pager.header.freelist_head);
            defer page.release();
            const next = format.FreelistPage.next(page.bytes());
            format.initPage(page.bytes(), zid.leaf_page_type, page.number);
            format.FreelistPage.setNext(page.bytes(), next);
            page.markDirty();
        }
    }.damage);
}
