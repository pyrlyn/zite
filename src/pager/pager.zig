//! The pager: page-level access to a database file.
//!
//! The pager reads pages through the page cache, verifies every page it
//! reads (checksum and page number), hands out pinned `Page` handles,
//! allocates and frees pages through a freelist, and writes dirty pages
//! back on `flush`.
//!
//! Durability in this milestone step: `flush` writes dirty pages, then the
//! header page, then syncs. That is durable once `flush` returns, but it is
//! **not atomic**: a crash during `flush`, or a dirty page evicted from the
//! cache before `flush`, can leave a mix of old and new pages. Torn pages are
//! always detected on read (`error.ChecksumMismatch`), never returned as
//! data. The WAL (next M1 step) makes commits atomic by sending all writes
//! through the log instead of the main file.
//!
//! Not thread-safe. The transaction manager will serialize access (single
//! writer, many readers; see docs/architecture.md).

const std = @import("std");
const format = @import("format.zig");
const cache_mod = @import("cache.zig");
const vfs = @import("../os/vfs.zig");

const PageNumber = format.PageNumber;
const PageType = format.PageType;
const DatabaseHeader = format.DatabaseHeader;
const PageCache = cache_mod.PageCache;
const FrameIndex = cache_mod.FrameIndex;

/// Default cache size in pages (4 MiB at the default page size).
pub const default_cache_pages: u32 = 1024;

pub const Options = struct {
    /// Page size for a new database. Ignored by `open`, which uses the
    /// size stored in the file.
    page_size: u32 = format.default_page_size,
    /// Number of pages the cache holds. At least `cache.min_capacity`.
    cache_pages: u32 = default_cache_pages,
};

pub const Error = vfs.Error || format.PageError || DatabaseHeader.DecodeError || PageCache.Error || error{
    /// The file ended before a page the header says exists.
    ShortRead,
    /// The page number is 0 (reserved for the header) or past the end.
    PageOutOfRange,
    /// The database already has the maximum number of pages.
    DatabaseFull,
    /// The page is still pinned and cannot be freed.
    PagePinned,
    /// The page is already on the freelist. Freeing it again would link the
    /// freelist to itself and hand the same page out twice.
    PageAlreadyFree,
    /// The freelist disagrees with the header: a link points outside the
    /// file, or the chain length does not match the stored count.
    CorruptFreelist,
    /// `create` was given a file that is not empty.
    FileNotEmpty,
    /// An option is out of range.
    InvalidOptions,
};

pub const Pager = struct {
    allocator: std.mem.Allocator,
    file: vfs.File,
    header: DatabaseHeader,
    header_dirty: bool,
    cache: PageCache,

    /// Creates a new, empty database in `file`, which must be empty. The
    /// header is written and synced before this returns.
    pub fn create(allocator: std.mem.Allocator, file: vfs.File, options: Options) Error!Pager {
        if (!format.isValidPageSize(options.page_size)) return error.InvalidOptions;
        if (options.cache_pages < cache_mod.min_capacity) return error.InvalidOptions;
        if (try file.length() != 0) return error.FileNotEmpty;

        var self: Pager = .{
            .allocator = allocator,
            .file = file,
            .header = .{
                .page_size = options.page_size,
                .page_count = 1,
                .freelist_head = format.null_page,
                .freelist_count = 0,
                .change_counter = 0,
            },
            .header_dirty = true,
            .cache = try PageCache.init(allocator, options.page_size, options.cache_pages),
        };
        errdefer self.cache.deinit();
        try self.flush();
        return self;
    }

    /// Opens an existing database. Fails with a specific error if the file
    /// is not a Zite database, uses another format version, or has a
    /// damaged header page.
    pub fn open(allocator: std.mem.Allocator, file: vfs.File, options: Options) Error!Pager {
        if (options.cache_pages < cache_mod.min_capacity) return error.InvalidOptions;

        var probe: [DatabaseHeader.probe_size]u8 = undefined;
        const probe_read = try file.readAt(&probe, 0);
        if (probe_read < probe.len) return error.NotADatabase;
        const header = try DatabaseHeader.decode(&probe);

        var self: Pager = .{
            .allocator = allocator,
            .file = file,
            .header = header,
            .header_dirty = false,
            .cache = try PageCache.init(allocator, header.page_size, options.cache_pages),
        };
        errdefer self.cache.deinit();

        // Verify the whole header page now that the page size is known.
        // Frame 0 is free scratch space: nothing is cached yet.
        const scratch = self.cache.data(0);
        try self.readPage(format.header_page_number, scratch);
        const page_header = try format.verify(scratch, format.header_page_number);
        if (page_header.page_type != .header) return error.UnexpectedPageType;

        const needed = @as(u64, header.page_count) * header.page_size;
        if (try file.length() < needed) return error.ShortRead;
        return self;
    }

    /// Releases memory. Does not flush: call `flush` first to keep changes.
    pub fn deinit(self: *Pager) void {
        std.debug.assert(self.cache.pinnedCount() == 0);
        self.cache.deinit();
        self.* = undefined;
    }

    pub fn pageSize(self: *const Pager) u32 {
        return self.header.page_size;
    }

    /// Number of pages in the database, including the header page.
    pub fn pageCount(self: *const Pager) PageNumber {
        return self.header.page_count;
    }

    pub fn freePageCount(self: *const Pager) u32 {
        return self.header.freelist_count;
    }

    /// Returns a pinned handle to an existing page. Release it with
    /// `Page.release`.
    pub fn get(self: *Pager, number: PageNumber) Error!Page {
        if (number == format.header_page_number or number >= self.header.page_count) {
            return error.PageOutOfRange;
        }
        if (self.cache.lookup(number)) |index| {
            self.cache.pin(index);
            return self.handle(index, number);
        }
        const index = try self.claimFrame(number);
        errdefer {
            self.cache.unpin(index);
            self.cache.discard(index);
        }
        const bytes = self.cache.data(index);
        try self.readPage(number, bytes);
        _ = try format.verify(bytes, number);
        return self.handle(index, number);
    }

    /// Allocates a page, reusing the freelist first, and initializes it as
    /// an empty page of `page_type`. The page is pinned and dirty.
    pub fn allocate(self: *Pager, page_type: PageType) Error!Page {
        std.debug.assert(page_type != .unused and page_type != .header and page_type != .freelist);
        if (self.header.freelist_head != format.null_page) {
            const number = self.header.freelist_head;
            var page = try self.get(number);
            errdefer page.release();
            if (page.pageType() != .freelist) return error.UnexpectedPageType;
            const next = format.FreelistPage.next(page.bytes());
            // The chain must stay consistent with the header: a link inside
            // the file, and the end of the chain exactly when the count
            // reaches zero. Checked before anything changes, because a
            // header that breaks this rule is refused by the next `open`.
            if (next >= self.header.page_count) return error.CorruptFreelist;
            if ((next == format.null_page) != (self.header.freelist_count == 1)) return error.CorruptFreelist;
            self.header.freelist_head = next;
            self.header.freelist_count -= 1;
            self.header_dirty = true;
            format.initPage(page.bytes(), page_type, number);
            page.markDirty();
            return page;
        }

        if (self.header.page_count == std.math.maxInt(PageNumber)) return error.DatabaseFull;
        const number = self.header.page_count;
        const index = try self.claimFrame(number);
        self.header.page_count += 1;
        self.header_dirty = true;
        format.initPage(self.cache.data(index), page_type, number);
        self.cache.markDirty(index);
        return self.handle(index, number);
    }

    /// Returns a page to the freelist. The page must not be pinned.
    pub fn free(self: *Pager, number: PageNumber) Error!void {
        if (self.cache.lookup(number)) |index| {
            if (self.cache.frames[index].pin_count > 0) return error.PagePinned;
        }
        var page = try self.get(number);
        defer page.release();
        if (page.pageType() == .freelist) return error.PageAlreadyFree;
        format.initPage(page.bytes(), .freelist, number);
        format.FreelistPage.setNext(page.bytes(), self.header.freelist_head);
        page.markDirty();
        self.header.freelist_head = number;
        self.header.freelist_count += 1;
        self.header_dirty = true;
    }

    /// Writes every dirty page and the header, then syncs the file.
    pub fn flush(self: *Pager) Error!void {
        for (self.cache.frames, 0..) |frame, i| {
            if (frame.in_use and frame.dirty) try self.writeBack(@intCast(i));
        }
        if (self.header_dirty) {
            self.header.change_counter +%= 1;
            const page = try self.allocator.alloc(u8, self.header.page_size);
            defer self.allocator.free(page);
            self.header.encodePage(page);
            try self.file.writeAt(page, 0);
        }
        try self.file.sync();
        self.header_dirty = false;
    }

    fn handle(self: *Pager, index: FrameIndex, number: PageNumber) Page {
        return .{ .pager = self, .frame = index, .number = number };
    }

    /// Gets a frame for `number` (not yet cached), writing back a dirty
    /// victim first. The frame is returned pinned, with undefined bytes.
    fn claimFrame(self: *Pager, number: PageNumber) Error!FrameIndex {
        const index = try self.cache.victim();
        const frame = self.cache.frames[index];
        if (frame.in_use and frame.dirty) try self.writeBack(index);
        self.cache.install(index, number);
        return index;
    }

    fn writeBack(self: *Pager, index: FrameIndex) Error!void {
        const frame = &self.cache.frames[index];
        const bytes = self.cache.data(index);
        format.seal(bytes);
        try self.file.writeAt(bytes, self.offsetOf(frame.page_number));
        frame.dirty = false;
    }

    fn readPage(self: *Pager, number: PageNumber, buffer: []u8) Error!void {
        try self.file.readExactAt(buffer, self.offsetOf(number));
    }

    fn offsetOf(self: *const Pager, number: PageNumber) u64 {
        return @as(u64, number) * self.header.page_size;
    }
};

/// A pinned page. While a handle is alive its bytes stay in memory at the
/// same address. Call `release` exactly once.
pub const Page = struct {
    pager: *Pager,
    frame: FrameIndex,
    number: PageNumber,

    /// The whole page, including the page header. Storage engines should
    /// normally use `payload`.
    pub fn bytes(self: Page) []u8 {
        return self.pager.cache.data(self.frame);
    }

    /// The page after its header: the part storage engines own.
    pub fn payload(self: Page) []u8 {
        return format.payload(self.bytes());
    }

    pub fn pageType(self: Page) PageType {
        return format.PageHeader.decode(self.bytes()).page_type;
    }

    /// Records that the page changed and must be written by `flush`.
    pub fn markDirty(self: Page) void {
        self.pager.cache.markDirty(self.frame);
    }

    pub fn release(self: *Page) void {
        self.pager.cache.unpin(self.frame);
        self.* = undefined;
    }
};

const testing = std.testing;
const MemFile = vfs.MemFile;

/// First page type available to storage engines; tests use it as a
/// stand-in for a real engine's pages.
const test_page_type = PageType.first_engine_type;
const small_page_size = format.min_page_size;

fn fillPattern(payload: []u8, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(payload);
}

fn matchesPattern(payload: []const u8, seed: u64) !bool {
    const expected = try testing.allocator.alloc(u8, payload.len);
    defer testing.allocator.free(expected);
    fillPattern(expected, seed);
    return std.mem.eql(u8, expected, payload);
}

fn expectPattern(payload: []const u8, seed: u64) !void {
    try testing.expect(try matchesPattern(payload, seed));
}

test "create, write, flush, reopen" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();

    var numbers: [3]PageNumber = undefined;
    {
        var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
        defer pager.deinit();
        for (&numbers, 0..) |*number, i| {
            var page = try pager.allocate(test_page_type);
            defer page.release();
            fillPattern(page.payload(), i);
            number.* = page.number;
        }
        try pager.flush();
    }

    var pager = try Pager.open(testing.allocator, mem.file(), .{ .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();
    try testing.expectEqual(small_page_size, pager.pageSize());
    try testing.expectEqual(@as(PageNumber, 4), pager.pageCount());
    for (numbers, 0..) |number, i| {
        var page = try pager.get(number);
        defer page.release();
        try testing.expectEqual(test_page_type, page.pageType());
        try expectPattern(page.payload(), i);
    }
}

test "OsFile-backed pager persists across reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const name = "pager.zite";
    var number: PageNumber = undefined;
    const seed = 7;
    {
        var os_file = try vfs.OsFile.open(io, tmp.dir, name, .create_new);
        defer os_file.close();
        var pager = try Pager.create(testing.allocator, os_file.file(), .{});
        defer pager.deinit();
        var page = try pager.allocate(test_page_type);
        fillPattern(page.payload(), seed);
        number = page.number;
        page.release();
        try pager.flush();
    }
    var os_file = try vfs.OsFile.open(io, tmp.dir, name, .open_existing);
    defer os_file.close();
    var pager = try Pager.open(testing.allocator, os_file.file(), .{});
    defer pager.deinit();
    var page = try pager.get(number);
    defer page.release();
    try expectPattern(page.payload(), seed);
}

test "freed pages are reused before the file grows" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();

    var a = try pager.allocate(test_page_type);
    const a_number = a.number;
    a.release();
    var b = try pager.allocate(test_page_type);
    b.release();

    try testing.expectError(error.PagePinned, blk: {
        var pinned = try pager.get(a_number);
        defer pinned.release();
        break :blk pager.free(a_number);
    });
    try pager.free(a_number);
    try testing.expectEqual(@as(u32, 1), pager.freePageCount());

    const count_before = pager.pageCount();
    var c = try pager.allocate(test_page_type);
    defer c.release();
    try testing.expectEqual(a_number, c.number);
    try testing.expectEqual(count_before, pager.pageCount());
    try testing.expectEqual(@as(u32, 0), pager.freePageCount());
    // A reused page starts zeroed.
    try testing.expect(std.mem.allEqual(u8, c.payload(), 0));
}

test "freeing a page twice is refused and keeps the freelist intact" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();

    var a = try pager.allocate(test_page_type);
    const a_number = a.number;
    a.release();
    try pager.free(a_number);
    try testing.expectError(error.PageAlreadyFree, pager.free(a_number));
    try testing.expectEqual(@as(u32, 1), pager.freePageCount());

    // The page comes back exactly once.
    var first = try pager.allocate(test_page_type);
    defer first.release();
    try testing.expectEqual(a_number, first.number);
    var second = try pager.allocate(test_page_type);
    defer second.release();
    try testing.expect(second.number != a_number);
    try testing.expectEqual(@as(u32, 0), pager.freePageCount());
}

test "allocate refuses a corrupt freelist without changing the header" {
    const Damage = enum { link_past_end, chain_too_short };
    for ([_]Damage{ .link_past_end, .chain_too_short }) |damage| {
        var mem = MemFile.init(testing.allocator);
        defer mem.deinit();
        const options: Options = .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity };
        var head: PageNumber = undefined;
        {
            var pager = try Pager.create(testing.allocator, mem.file(), options);
            defer pager.deinit();
            var pages: [2]PageNumber = undefined;
            for (&pages) |*number| {
                var page = try pager.allocate(test_page_type);
                number.* = page.number;
                page.release();
            }
            // Freelist: pages[1] -> pages[0] -> end (two entries).
            try pager.free(pages[0]);
            try pager.free(pages[1]);
            head = pages[1];
            try pager.flush();
        }
        // Damage the head page's link and re-seal it, so only the freelist
        // logic can notice.
        const buffer = try testing.allocator.alloc(u8, small_page_size);
        defer testing.allocator.free(buffer);
        try mem.file().readExactAt(buffer, @as(u64, head) * small_page_size);
        format.FreelistPage.setNext(buffer, switch (damage) {
            .link_past_end => 1000,
            .chain_too_short => format.null_page,
        });
        format.seal(buffer);
        try mem.file().writeAt(buffer, @as(u64, head) * small_page_size);

        var pager = try Pager.open(testing.allocator, mem.file(), options);
        defer pager.deinit();
        const count_before = pager.freePageCount();
        try testing.expectError(error.CorruptFreelist, pager.allocate(test_page_type));
        try testing.expectEqual(count_before, pager.freePageCount());
        try testing.expectEqual(head, pager.header.freelist_head);
        try testing.expectEqual(@as(u32, 0), pager.cache.pinnedCount());
    }
}

test "get rejects page 0 and pages past the end" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();
    try testing.expectError(error.PageOutOfRange, pager.get(format.header_page_number));
    try testing.expectError(error.PageOutOfRange, pager.get(pager.pageCount()));
}

test "create and open validate their inputs" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    try testing.expectError(error.InvalidOptions, Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size + 1 }));
    try testing.expectError(error.InvalidOptions, Pager.create(testing.allocator, mem.file(), .{ .cache_pages = cache_mod.min_capacity - 1 }));
    try testing.expectError(error.NotADatabase, Pager.open(testing.allocator, mem.file(), .{}));

    try mem.file().writeAt("this is not a database file, it is just some text.......................", 0);
    try testing.expectError(error.FileNotEmpty, Pager.create(testing.allocator, mem.file(), .{}));
    try testing.expectError(error.NotADatabase, Pager.open(testing.allocator, mem.file(), .{}));
}

test "open detects a damaged header page and a truncated file" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    {
        var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
        defer pager.deinit();
        var page = try pager.allocate(test_page_type);
        page.release();
        try pager.flush();
    }

    // Flip a byte past the probe region: decode succeeds, checksum fails.
    var original: [1]u8 = undefined;
    const damaged_offset = small_page_size - 1;
    try mem.file().readExactAt(&original, damaged_offset);
    try mem.file().writeAt(&.{original[0] ^ 1}, damaged_offset);
    try testing.expectError(error.ChecksumMismatch, Pager.open(testing.allocator, mem.file(), .{ .cache_pages = cache_mod.min_capacity }));
    try mem.file().writeAt(&original, damaged_offset);

    try mem.file().setLength(small_page_size);
    try testing.expectError(error.ShortRead, Pager.open(testing.allocator, mem.file(), .{ .cache_pages = cache_mod.min_capacity }));
}

test "reading a corrupted data page fails instead of returning garbage" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();
    var page = try pager.allocate(test_page_type);
    const number = page.number;
    page.release();
    try pager.flush();

    // Drop the cached copy by filling the cache with other pages.
    var i: u32 = 0;
    while (i < cache_mod.min_capacity) : (i += 1) {
        var other = try pager.allocate(test_page_type);
        other.release();
    }
    try mem.file().writeAt(&.{0xee}, @as(u64, number) * small_page_size + format.PageHeader.size);
    try testing.expectError(error.ChecksumMismatch, pager.get(number));

    // A page written at the wrong offset is reported as misdirected.
    const buffer = try testing.allocator.alloc(u8, small_page_size);
    defer testing.allocator.free(buffer);
    format.initPage(buffer, test_page_type, number + 1);
    format.seal(buffer);
    try mem.file().writeAt(buffer, @as(u64, number) * small_page_size);
    try testing.expectError(error.MisdirectedPage, pager.get(number));
}

test "I/O errors propagate and leave the pager usable" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();
    var page = try pager.allocate(test_page_type);
    page.release();

    mem.faults.fail_writes_after = mem.stats.writes;
    try testing.expectError(error.InputOutput, pager.flush());
    mem.faults = .{};
    try pager.flush();

    mem.faults.fail_syncs_after = mem.stats.syncs;
    try testing.expectError(error.InputOutput, pager.flush());
    mem.faults = .{};
    try pager.flush();
}

test "pinning every frame reports CacheFull" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var pager = try Pager.create(testing.allocator, mem.file(), .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity });
    defer pager.deinit();

    var pages: [cache_mod.min_capacity]Page = undefined;
    for (&pages) |*page| page.* = try pager.allocate(test_page_type);
    try testing.expectError(error.CacheFull, pager.allocate(test_page_type));
    for (&pages) |*page| page.release();
}

/// Model-based test: random allocate/write/free/flush/reopen sequences
/// against an in-memory model, with a tiny cache to force evictions.
fn runModelTest(random: std.Random, operations: u32) !void {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const options: Options = .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity };
    var pager = try Pager.create(testing.allocator, mem.file(), options);
    var pager_open = true;
    defer if (pager_open) pager.deinit();

    // Live page number -> seed of the pattern it should hold.
    var model: std.AutoArrayHashMapUnmanaged(PageNumber, u64) = .empty;
    defer model.deinit(testing.allocator);

    const Operation = enum { allocate, rewrite, free, flush, reopen };
    var step: u32 = 0;
    while (step < operations) : (step += 1) {
        const operation = random.enumValue(Operation);
        switch (operation) {
            .allocate => {
                var page = try pager.allocate(test_page_type);
                defer page.release();
                const seed = random.int(u64);
                fillPattern(page.payload(), seed);
                try model.put(testing.allocator, page.number, seed);
            },
            .rewrite => if (model.count() > 0) {
                const index = random.uintLessThan(usize, model.count());
                const number = model.keys()[index];
                var page = try pager.get(number);
                defer page.release();
                try expectPattern(page.payload(), model.values()[index]);
                const seed = random.int(u64);
                fillPattern(page.payload(), seed);
                page.markDirty();
                model.values()[index] = seed;
            },
            .free => if (model.count() > 0) {
                const index = random.uintLessThan(usize, model.count());
                try pager.free(model.keys()[index]);
                model.swapRemoveAt(index);
            },
            .flush => try pager.flush(),
            .reopen => {
                try pager.flush();
                pager.deinit();
                pager_open = false;
                pager = try Pager.open(testing.allocator, mem.file(), options);
                pager_open = true;
            },
        }
        // Every page is either live or on the freelist.
        try testing.expectEqual(pager.pageCount() - 1, @as(u32, @intCast(model.count())) + pager.freePageCount());
    }

    var it = model.iterator();
    while (it.next()) |entry| {
        var page = try pager.get(entry.key_ptr.*);
        defer page.release();
        try expectPattern(page.payload(), entry.value_ptr.*);
    }
}

test "model test: random operations with evictions and reopens" {
    const seeds = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const operations_per_seed = 400;
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        try runModelTest(prng.random(), operations_per_seed);
    }
}

test "crash after flush keeps every flushed page" {
    const crash_seed = 99;
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const options: Options = .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity };
    var numbers: std.ArrayList(PageNumber) = .empty;
    defer numbers.deinit(testing.allocator);
    {
        var pager = try Pager.create(testing.allocator, mem.file(), options);
        defer pager.deinit();
        var i: u64 = 0;
        const pages = cache_mod.min_capacity * 2;
        while (i < pages) : (i += 1) {
            var page = try pager.allocate(test_page_type);
            defer page.release();
            fillPattern(page.payload(), i);
            try numbers.append(testing.allocator, page.number);
        }
        try pager.flush();
    }
    var prng = std.Random.DefaultPrng.init(crash_seed);
    try mem.crash(.{ .tear = .{ .random = prng.random() } });

    var pager = try Pager.open(testing.allocator, mem.file(), options);
    defer pager.deinit();
    for (numbers.items, 0..) |number, i| {
        var page = try pager.get(number);
        defer page.release();
        try expectPattern(page.payload(), i);
    }
}

test "torn writes during a failed flush are detected, never returned as data" {
    // Without a WAL, a crash mid-flush may lose or tear pages. The guarantee
    // checked here: every page read after the crash is either the old
    // version, the new version, or an error. Never a mix.
    const seeds = [_]u64{ 11, 12, 13, 14, 15, 16, 17, 18 };
    const pages = 6;
    const old_base = 1000;
    const new_base = 2000;
    const tear_sector_size = small_page_size / 4;
    for (seeds) |seed| {
        var mem = MemFile.init(testing.allocator);
        defer mem.deinit();
        // Large cache: no evictions, so nothing is written before flush.
        const options: Options = .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity * 2 };
        var numbers: [pages]PageNumber = undefined;
        {
            var pager = try Pager.create(testing.allocator, mem.file(), options);
            defer pager.deinit();
            for (&numbers, 0..) |*number, i| {
                var page = try pager.allocate(test_page_type);
                defer page.release();
                fillPattern(page.payload(), old_base + i);
                number.* = page.number;
            }
            try pager.flush();

            for (numbers, 0..) |number, i| {
                var page = try pager.get(number);
                defer page.release();
                fillPattern(page.payload(), new_base + i);
                page.markDirty();
            }
            mem.faults.fail_syncs_after = mem.stats.syncs;
            try testing.expectError(error.InputOutput, pager.flush());
            mem.faults = .{};
        }
        // Sectors smaller than a page, so a single page can be torn.
        var prng = std.Random.DefaultPrng.init(seed);
        try mem.crash(.{ .tear = .{ .random = prng.random(), .sector_size = tear_sector_size } });

        var pager = Pager.open(testing.allocator, mem.file(), options) catch |err| {
            try testing.expectEqual(error.ChecksumMismatch, err);
            continue;
        };
        defer pager.deinit();
        for (numbers, 0..) |number, i| {
            var page = pager.get(number) catch |err| {
                try testing.expectEqual(error.ChecksumMismatch, err);
                continue;
            };
            defer page.release();
            const is_old = try matchesPattern(page.payload(), old_base + i);
            const is_new = try matchesPattern(page.payload(), new_base + i);
            try testing.expect(is_old or is_new);
        }
    }
}
