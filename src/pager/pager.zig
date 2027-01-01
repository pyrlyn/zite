//! The pager: transactional page-level access to a database.
//!
//! The pager reads pages through the page cache, verifies every page it
//! reads (checksum and page number), hands out pinned `Page` handles,
//! allocates and frees pages through a freelist, and makes changes atomic
//! and durable through the write-ahead log (`wal.zig`):
//!
//! * Changes stay in the cache (or, if evicted, in uncommitted WAL frames)
//!   until `commit`, which appends the remaining dirty pages and a commit
//!   frame carrying the new header page. A crash before the commit frame
//!   is in the log loses the whole transaction; after it, keeps all of it.
//! * `rollback` discards the open transaction.
//! * `checkpoint` copies committed pages from the log into the main file
//!   and empties the log. It also runs automatically after a commit once
//!   the log holds `Options.autocheckpoint_frames` frames. Free pages at
//!   the end of the database are cut off, so the file can shrink.
//!
//! The main file is written only by checkpoint, so a crash never leaves it
//! with a page the log cannot replace.
//!
//! * `beginSnapshot` fixes the last commit for a reader. `getSnapshot` reads
//!   pages as of that commit, whatever the writer changes or commits later.
//!   A checkpoint would overwrite what readers still use, so it waits until
//!   no snapshot and no memory-mapped view is open.
//!
//! Not thread-safe: readers and the writer may be open at the same time, but
//! their calls must not overlap (see docs/architecture.md).

const std = @import("std");
const builtin = @import("builtin");
const format = @import("format.zig");
const cache_mod = @import("cache.zig");
const wal_mod = @import("wal.zig");
const vfs = @import("../os/vfs.zig");

const PageNumber = format.PageNumber;
const PageType = format.PageType;
const DatabaseHeader = format.DatabaseHeader;
const PageCache = cache_mod.PageCache;
const FrameIndex = cache_mod.FrameIndex;
const FrameNumber = wal_mod.FrameNumber;
const Wal = wal_mod.Wal;

/// Default cache size in pages (4 MiB at the default page size).
pub const default_cache_pages: u32 = 1024;

/// Consecutive pages a checkpoint writes with one call.
const checkpoint_run_pages: usize = 64;

/// `Page.frame` of a page served from the memory map.
const mapped_frame: FrameIndex = std.math.maxInt(FrameIndex);

/// Default log size, in frames, that triggers an automatic checkpoint
/// (about 4 MiB at the default page size).
pub const default_autocheckpoint_frames: u32 = 1000;

/// When the pager calls `sync`. Mirrors SQLite's `synchronous` pragma in
/// WAL mode so benchmarks compare like with like.
pub const Synchronous = enum {
    /// Never sync. Fastest; a power loss can lose committed transactions
    /// or corrupt the database.
    off,
    /// Sync the log only before a checkpoint. A power loss can lose recent
    /// commits but never corrupts the database.
    normal,
    /// Sync the log on every commit. A commit that returned is durable.
    full,
};

pub const Options = struct {
    /// Page size for a new database. Ignored by `open`, which uses the
    /// size stored in the file.
    page_size: u32 = format.default_page_size,
    /// Number of pages the cache holds. At least `cache.min_capacity`.
    /// Snapshots have a cache of their own with the same limit, allocated
    /// when the first snapshot reads a page that the memory map cannot serve.
    cache_pages: u32 = default_cache_pages,
    synchronous: Synchronous = .full,
    /// Checkpoint after a commit once the log holds at least this many
    /// frames and no reader needs it. 0 disables automatic checkpoints.
    autocheckpoint_frames: u32 = default_autocheckpoint_frames,
    /// Bytes of address space to map the main file with for `getReadOnly`.
    /// 0 disables memory-mapped reads. Pages past the map, past the end of
    /// the main file, or newer in the log are read through the cache.
    mmap_size: usize = 0,
};

pub const Error = vfs.Error || format.PageError || DatabaseHeader.DecodeError || PageCache.Error || wal_mod.Error || error{
    /// A file ended before a page the header says exists.
    ShortRead,
    /// The page number is 0 (reserved for the header) or past the end.
    PageOutOfRange,
    /// The database already has the maximum number of pages.
    DatabaseFull,
    /// The page is pinned: it cannot be freed, and commit, rollback and
    /// checkpoint need every page released first.
    PagePinned,
    /// The page is already on the freelist. Freeing it again would link the
    /// freelist to itself and hand the same page out twice.
    PageAlreadyFree,
    /// The freelist disagrees with the header: a link points outside the
    /// file, or the chain length does not match the stored count.
    CorruptFreelist,
    /// `checkpoint` was called with uncommitted changes.
    TransactionActive,
    /// `checkpoint` was called while a snapshot is open.
    SnapshotActive,
    /// `create` was given a database file that is not empty.
    FileNotEmpty,
    /// An option is out of range.
    InvalidOptions,
};

/// The database as of one commit. It stays readable until `endSnapshot`.
pub const Snapshot = struct {
    /// Log frames before this one belong to the snapshot.
    frames: FrameNumber,
    /// Pages in the database, including the header page.
    page_count: PageNumber,
    freelist_head: PageNumber,
    freelist_count: u32,
};

pub const Pager = struct {
    allocator: std.mem.Allocator,
    file: vfs.File,
    wal: Wal,
    /// The header as the open transaction sees it.
    header: DatabaseHeader,
    /// The header as of the last commit; restored by rollback.
    committed_header: DatabaseHeader,
    header_dirty: bool,
    /// The writer's pages, newest version only.
    cache: PageCache,
    /// Page versions read by snapshots. They never change, so the writer can
    /// go on while a reader has one pinned.
    snapshot_cache: ?PageCache = null,
    open_snapshots: u32 = 0,
    /// Pages served from the memory map and not released yet.
    mapped_views: u32 = 0,
    synchronous: Synchronous,
    autocheckpoint_frames: u32,
    /// One page of scratch space for the header page and checkpoints.
    scratch: []u8,
    /// Error from the last automatic checkpoint, if it failed. The commit
    /// that triggered it still succeeded; the next commit retries.
    last_checkpoint_error: ?Error = null,
    /// Successful checkpoints since this pager was opened.
    checkpoint_count: u64 = 0,
    /// Read-only map of the main file, if enabled and supported.
    mapping: ?vfs.Mapping = null,
    /// Pages wholly inside both the main file and the map.
    mapped_pages: PageNumber = 0,
    /// Main-file pages whose checksum was verified since open (or that this
    /// pager wrote itself). A page is verified once per open, not on every
    /// cache fill: later reads of the same unchanged bytes skip the check.
    verified: std.DynamicBitSetUnmanaged = .{},

    /// Creates a new, empty database. `file` must be empty; `wal_file` is
    /// truncated. Both are synced before this returns (unless
    /// `synchronous` is `off`).
    pub fn create(allocator: std.mem.Allocator, file: vfs.File, wal_file: vfs.File, options: Options) Error!Pager {
        if (!format.isValidPageSize(options.page_size)) return error.InvalidOptions;
        if (options.cache_pages < cache_mod.min_capacity) return error.InvalidOptions;
        if (try file.length() != 0) return error.FileNotEmpty;
        const sync_files = options.synchronous != .off;

        const header: DatabaseHeader = .{
            .page_size = options.page_size,
            .page_count = 1,
            .freelist_head = format.null_page,
            .freelist_count = 0,
            .change_counter = 0,
        };
        // Reset the log before the main file gets a header: a log left over
        // from an older database must never be replayed onto this one.
        var wal = try Wal.create(allocator, wal_file, options.page_size, Wal.randomSalt(wal_file), sync_files);
        errdefer wal.deinit();

        var self = try init(allocator, file, wal, header, options);
        errdefer self.deinitBuffers();
        header.encodePage(self.scratch);
        try file.writeAt(self.scratch, 0);
        if (sync_files) try file.sync();
        return self;
    }

    /// Opens an existing database and recovers every committed transaction
    /// from its log. Fails with a specific error if the file is not a Zite
    /// database, uses another format version, or has a damaged header page
    /// that the log cannot replace.
    pub fn open(allocator: std.mem.Allocator, file: vfs.File, wal_file: vfs.File, options: Options) Error!Pager {
        if (options.cache_pages < cache_mod.min_capacity) return error.InvalidOptions;

        // The page size comes from the main file, or from the log if the
        // main header was torn during a checkpoint.
        var probe: [DatabaseHeader.probe_size]u8 = undefined;
        const probe_read = try file.readAt(&probe, 0);
        var main_error: DatabaseHeader.DecodeError = error.NotADatabase;
        const main_header: ?DatabaseHeader = if (probe_read < probe.len) null else DatabaseHeader.decode(&probe) catch |err| blk: {
            main_error = err;
            break :blk null;
        };
        const page_size = if (main_header) |h| h.page_size else (try walPageSize(wal_file)) orelse return main_error;

        var wal = try Wal.open(allocator, wal_file, page_size, options.synchronous != .off);
        errdefer wal.deinit();

        // Placeholder header until the real one is read below.
        var self = try init(allocator, file, wal, .{
            .page_size = page_size,
            .page_count = 1,
            .freelist_head = format.null_page,
            .freelist_count = 0,
            .change_counter = 0,
        }, options);
        errdefer self.deinitBuffers();

        const in_log = self.wal.findLatest(format.header_page_number) != null;
        self.readPage(format.header_page_number, self.scratch) catch |err| switch (err) {
            error.ShortRead => return if (main_header == null) main_error else err,
            else => return err,
        };
        const page_header = try format.verify(self.scratch, format.header_page_number);
        if (page_header.page_type != .header) return error.UnexpectedPageType;
        const header = try DatabaseHeader.decode(self.scratch[0..DatabaseHeader.probe_size]);
        if (header.page_size != page_size) return error.CorruptHeader;
        if (in_log and self.wal.committed_page_count != header.page_count) return error.CorruptHeader;
        self.header = header;
        self.committed_header = header;
        return self;
    }

    fn init(allocator: std.mem.Allocator, file: vfs.File, wal: Wal, header: DatabaseHeader, options: Options) Error!Pager {
        var cache = try PageCache.init(allocator, header.page_size, options.cache_pages);
        errdefer cache.deinit();
        const scratch = try allocator.alloc(u8, header.page_size);
        errdefer allocator.free(scratch);
        var mapping: ?vfs.Mapping = null;
        var mapped_pages: PageNumber = 0;
        errdefer if (mapping) |m| m.unmap();
        if (options.mmap_size >= header.page_size) {
            mapping = file.map(options.mmap_size);
            if (mapping != null) mapped_pages = mappedPageCount(try file.length(), options.mmap_size, header.page_size);
        }
        return .{
            .mapping = mapping,
            .mapped_pages = mapped_pages,

            .allocator = allocator,
            .file = file,
            .wal = wal,
            .header = header,
            .committed_header = header,
            .header_dirty = false,
            .cache = cache,
            .synchronous = options.synchronous,
            .autocheckpoint_frames = options.autocheckpoint_frames,
            .scratch = scratch,
        };
    }

    fn mappedPageCount(file_length: u64, map_length: usize, page_size: u32) PageNumber {
        const covered = @min(file_length, map_length) / page_size;
        return @intCast(@min(covered, std.math.maxInt(PageNumber)));
    }

    fn deinitBuffers(self: *Pager) void {
        if (self.mapping) |m| m.unmap();
        self.verified.deinit(self.allocator);
        self.allocator.free(self.scratch);
        self.cache.deinit();
        if (self.snapshot_cache) |*cache| cache.deinit();
    }

    /// Releases memory. Uncommitted changes are lost; committed ones are in
    /// the log and are recovered by the next `open`.
    pub fn deinit(self: *Pager) void {
        std.debug.assert(self.cache.pinnedCount() == 0);
        std.debug.assert(self.open_snapshots == 0 and !self.readerHoldsPage());
        self.deinitBuffers();
        self.wal.deinit();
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

    /// Committed frames currently in the log.
    pub fn walFrames(self: *const Pager) u32 {
        return self.wal.committed_frames;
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
        if (self.wal.findLatest(number)) |frame| {
            try self.wal.readFrame(frame, bytes);
            _ = try format.verify(bytes, number);
        } else {
            if (self.mappedBytes(number)) |mapped| {
                // Copy from the map: no system call per cache miss.
                @memcpy(bytes, mapped);
            } else {
                try self.file.readExactAt(bytes, self.offsetOf(number));
            }
            try self.verifyMainPage(bytes, number);
        }
        return self.handle(index, number);
    }

    /// Like `get`, but may return the page straight from the memory map
    /// of the main file, without a copy or a cache frame. The page must not
    /// be modified (the map is read-only). Falls back to `get`. No checkpoint
    /// runs until the page is released.
    pub fn getReadOnly(self: *Pager, number: PageNumber) Error!Page {
        if (self.mapping == null) return self.get(number);
        if (number == format.header_page_number or number >= self.header.page_count) {
            return error.PageOutOfRange;
        }
        if (number >= self.mapped_pages or self.cache.lookup(number) != null or self.wal.findLatest(number) != null) {
            return self.get(number);
        }
        return self.mappedPage(number);
    }

    fn mappedPage(self: *Pager, number: PageNumber) Error!Page {
        const bytes = self.mappedBytes(number).?;
        try self.verifyMainPage(bytes, number);
        self.mapped_views += 1;
        return .{ .pager = self, .frame = mapped_frame, .number = number, .mapped = bytes.ptr };
    }

    /// Fixes the last commit for a reader, also while a transaction is open.
    /// Close it with `endSnapshot`: until then no checkpoint runs and the log
    /// keeps growing.
    pub fn beginSnapshot(self: *Pager) Snapshot {
        self.open_snapshots += 1;
        const header = &self.committed_header;
        return .{
            .frames = self.wal.committed_frames,
            .page_count = header.page_count,
            .freelist_head = header.freelist_head,
            .freelist_count = header.freelist_count,
        };
    }

    /// Every page read from the snapshot must be released first.
    pub fn endSnapshot(self: *Pager, snapshot: Snapshot) void {
        std.debug.assert(self.open_snapshots > 0 and snapshot.frames <= self.wal.committed_frames);
        self.open_snapshots -= 1;
    }

    /// Returns a pinned page as it was when `snapshot` began. The page must
    /// not be modified. The main file holds the version of every page that the
    /// snapshot does not find in the log, because only a checkpoint writes it.
    pub fn getSnapshot(self: *Pager, snapshot: Snapshot, number: PageNumber) Error!Page {
        std.debug.assert(self.open_snapshots > 0);
        if (number == format.header_page_number or number >= snapshot.page_count) return error.PageOutOfRange;
        const in_log = self.wal.findCommitted(number, snapshot.frames);
        if (in_log == null and self.mappedBytes(number) != null) return self.mappedPage(number);

        if (self.snapshot_cache == null) {
            self.snapshot_cache = try PageCache.init(self.allocator, self.header.page_size, self.cache.capacity());
        }
        const cache = &self.snapshot_cache.?;
        const key = versionKey(number, in_log);
        if (cache.lookup(key)) |index| {
            cache.pin(index);
            return .{ .pager = self, .frame = index, .number = number, .in_snapshot = true };
        }
        const index = try cache.victim();
        cache.install(index, key);
        errdefer {
            cache.unpin(index);
            cache.discard(index);
        }
        const bytes = cache.data(index);
        if (self.cachedVersion(number, in_log)) |cached| {
            @memcpy(bytes, cached);
        } else if (in_log) |frame| {
            try self.wal.readFrame(frame, bytes);
            _ = try format.verify(bytes, number);
        } else {
            try self.file.readExactAt(bytes, self.offsetOf(number));
            try self.verifyMainPage(bytes, number);
        }
        return .{ .pager = self, .frame = index, .number = number, .in_snapshot = true };
    }

    /// Key of one version of a page in the snapshot cache: its log frame, or
    /// the page number for the version in the main file.
    fn versionKey(number: PageNumber, in_log: ?FrameNumber) cache_mod.Key {
        const log_bit = 1 << 32;
        return if (in_log) |frame| log_bit | @as(cache_mod.Key, frame) else number;
    }

    /// The writer's copy of a page, if it is the version in `in_log`.
    fn cachedVersion(self: *Pager, number: PageNumber, in_log: ?FrameNumber) ?[]const u8 {
        const index = self.cache.lookup(number) orelse return null;
        if (self.cache.frames[index].dirty or self.wal.findLatest(number) != in_log) return null;
        return self.cache.data(index);
    }

    /// True while a reader uses a page that a checkpoint could overwrite.
    fn readerHoldsPage(self: *const Pager) bool {
        if (self.mapped_views != 0) return true;
        return if (self.snapshot_cache) |*cache| cache.pinnedCount() != 0 else false;
    }

    /// The main-file bytes of a page through the map, if the map covers it.
    fn mappedBytes(self: *const Pager, number: PageNumber) ?[]const u8 {
        const m = self.mapping orelse return null;
        if (number >= self.mapped_pages) return null;
        return m.bytes[@intCast(self.offsetOf(number))..][0..self.header.page_size];
    }

    fn isVerified(self: *const Pager, number: PageNumber) bool {
        return number < self.verified.bit_length and self.verified.isSet(number);
    }

    fn markVerified(self: *Pager, number: PageNumber) Error!void {
        if (number >= self.verified.bit_length) {
            const wanted = @max(@as(usize, number) + 1, self.verified.bit_length * 2);
            try self.verified.resize(self.allocator, wanted, false);
        }
        self.verified.set(number);
    }

    fn verifyMainPage(self: *Pager, bytes: []const u8, number: PageNumber) Error!void {
        if (self.isVerified(number)) return;
        _ = try format.verify(bytes, number);
        try self.markVerified(number);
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

    /// True if the open transaction changed anything.
    pub fn hasChanges(self: *const Pager) bool {
        if (self.header_dirty or self.wal.hasPending()) return true;
        for (self.cache.frames) |frame| {
            if (frame.in_use and frame.dirty) return true;
        }
        return false;
    }

    /// Commits the open transaction: appends every dirty page and a commit
    /// frame to the log, then syncs it if `synchronous` is `full`.
    ///
    /// If an error occurs before the commit frame is in the log, the
    /// transaction is rolled back. If syncing fails after that, the
    /// transaction is committed in memory but its durability is unknown;
    /// reopen the database to learn what survived.
    pub fn commit(self: *Pager) Error!void {
        if (self.cache.pinnedCount() != 0) return error.PagePinned;
        if (!self.hasChanges()) return;

        try self.commitToLog();
        if (self.synchronous == .full) try self.wal.sync();
        // With a reader open the log grows; a later commit runs the checkpoint.
        if (self.open_snapshots != 0 or self.mapped_views != 0) return;
        if (self.autocheckpoint_frames != 0 and self.wal.committed_frames >= self.autocheckpoint_frames) {
            // The commit already succeeded; a failed checkpoint is retried
            // after the next commit and reported through
            // `last_checkpoint_error`.
            self.checkpoint() catch |err| {
                self.last_checkpoint_error = err;
                return;
            };
        }
    }

    /// Appends the open transaction to the log and makes it the committed
    /// state. On error the transaction is rolled back, unless its commit
    /// frame is already in the log.
    fn commitToLog(self: *Pager) Error!void {
        const committed_before = self.wal.committed_frames;
        var next_header = self.header;
        next_header.change_counter +%= 1;
        self.appendTransaction(next_header) catch |err| {
            if (self.wal.committed_frames == committed_before) self.discardTransaction();
            return err;
        };
        self.header = next_header;
        self.committed_header = next_header;
        self.header_dirty = false;
    }

    /// Discards the open transaction. Every page must be released first.
    pub fn rollback(self: *Pager) Error!void {
        if (self.cache.pinnedCount() != 0) return error.PagePinned;
        self.discardTransaction();
    }

    /// Copies the latest committed version of every page in the log into
    /// the main file, syncs it, and empties the log. Free pages at the end
    /// of the database are given back to the file system. Fails with
    /// `error.TransactionActive` if there are uncommitted changes, with
    /// `error.SnapshotActive` while a snapshot is open and with
    /// `error.PagePinned` while any page is in use.
    pub fn checkpoint(self: *Pager) Error!void {
        if (self.open_snapshots != 0) return error.SnapshotActive;
        if (self.cache.pinnedCount() != 0 or self.readerHoldsPage()) return error.PagePinned;
        if (self.hasChanges()) return error.TransactionActive;
        if (self.wal.committed_frames == 0) return;
        // The log starts again at frame 0 and the main file changes: both
        // give the keys of this cache a new meaning.
        if (self.snapshot_cache) |*cache| cache.clear();
        const sync_files = self.synchronous != .off;
        // The shorter page count is committed to the log like any other
        // change, so a crash finds either the old or the new end of the
        // database, and the main file is cut only after the log is durable.
        self.cutTrailingFreePages() catch |err| switch (err) {
            // `allocate` reports a damaged freelist. It must not keep the
            // log from being emptied.
            error.CorruptFreelist, error.ChecksumMismatch, error.MisdirectedPage, error.UnexpectedPageType => {},
            else => return err,
        };
        // The log must be durable before the main file is overwritten: if
        // the copy is torn by a crash, recovery rebuilds it from the log.
        if (sync_files) try self.wal.sync();
        try self.copyLogToMain();
        if (sync_files) try self.file.sync();
        try self.wal.reset(sync_files);
        self.last_checkpoint_error = null;
        self.checkpoint_count += 1;
    }

    /// Takes the free pages at the end of the database off the freelist,
    /// lowers the page count to match and commits that to the log. Does
    /// nothing (after one page read) if the last page is in use; otherwise
    /// reads the whole freelist.
    fn cutTrailingFreePages(self: *Pager) Error!void {
        if (self.header.freelist_count == 0) return;
        {
            var last = try self.getReadOnly(self.header.page_count - 1);
            defer last.release();
            if (last.pageType() != .freelist) return;
        }
        const chain = try self.readFreelist();
        defer self.allocator.free(chain);
        var is_free = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.header.page_count);
        defer is_free.deinit(self.allocator);
        for (chain) |number| is_free.set(number);
        var page_count = self.header.page_count;
        while (is_free.isSet(page_count - 1)) page_count -= 1;
        if (page_count == self.header.page_count) return;

        try self.shortenFreelist(chain, page_count);
        try self.commitToLog();

        // The database may grow again over the pages just cut.
        for (self.cache.frames, 0..) |frame, i| {
            if (frame.in_use and frame.key >= page_count) self.cache.discard(@intCast(i));
        }
    }

    /// Lowers the page count to `page_count` and links every page of `chain`
    /// that stays to the next one that stays. Writes only pages whose link
    /// changes. On error the transaction is rolled back.
    fn shortenFreelist(self: *Pager, chain: []const PageNumber, page_count: PageNumber) Error!void {
        errdefer self.discardTransaction();
        var kept: u32 = 0;
        var head = format.null_page;
        var previous = format.null_page;
        var previous_next = format.null_page;
        for (chain, 1..) |number, next_index| {
            if (number >= page_count) continue;
            if (previous == format.null_page) head = number else if (previous_next != number) try self.setFreelistLink(previous, number);
            previous = number;
            previous_next = if (next_index < chain.len) chain[next_index] else format.null_page;
            kept += 1;
        }
        if (previous_next != format.null_page) try self.setFreelistLink(previous, format.null_page);
        self.header.freelist_head = head;
        self.header.freelist_count = kept;
        self.header.page_count = page_count;
        self.header_dirty = true;
    }

    /// The numbers of all free pages, in the order `allocate` would take
    /// them. The caller frees the slice.
    fn readFreelist(self: *Pager) Error![]PageNumber {
        const chain = try self.allocator.alloc(PageNumber, self.header.freelist_count);
        errdefer self.allocator.free(chain);
        var number = self.header.freelist_head;
        for (chain) |*entry| {
            if (number == format.null_page or number >= self.header.page_count) return error.CorruptFreelist;
            var page = try self.getReadOnly(number);
            defer page.release();
            if (page.pageType() != .freelist) return error.UnexpectedPageType;
            entry.* = number;
            number = format.FreelistPage.next(page.bytes());
        }
        // A chain with a cycle never ends, so it does not end here.
        if (number != format.null_page) return error.CorruptFreelist;
        return chain;
    }

    fn setFreelistLink(self: *Pager, number: PageNumber, next: PageNumber) Error!void {
        var page = try self.get(number);
        defer page.release();
        format.FreelistPage.setNext(page.bytes(), next);
        page.markDirty();
    }

    /// Copies the latest committed version of every logged page into the
    /// main file in page order, one write per run of consecutive pages, and
    /// cuts the file to the page count.
    fn copyLogToMain(self: *Pager) Error!void {
        const entry_buffer = try self.allocator.alloc(wal_mod.Wal.LatestEntry, self.wal.index.count());
        defer self.allocator.free(entry_buffer);
        var it = self.wal.latestCommitted();
        var n: usize = 0;
        while (it.next()) |entry| {
            // A page cut off since it was logged is not part of the database.
            if (entry.page >= self.header.page_count) continue;
            entry_buffer[n] = entry;
            n += 1;
        }
        const entries = entry_buffer[0..n];
        std.mem.sort(wal_mod.Wal.LatestEntry, entries, {}, lessByPage);

        const page_size: usize = self.header.page_size;
        const run_buffer = try self.allocator.alloc(u8, page_size * checkpoint_run_pages);
        defer self.allocator.free(run_buffer);
        var i: usize = 0;
        while (i < entries.len) {
            var run: usize = 0;
            while (run < checkpoint_run_pages and i + run < entries.len and entries[i + run].page == entries[i].page + run) : (run += 1) {
                try self.wal.readFrame(entries[i + run].frame, run_buffer[run * page_size ..][0..page_size]);
            }
            try self.file.writeAt(run_buffer[0 .. run * page_size], self.offsetOf(entries[i].page));
            // New bytes on disk: verify them again on their next read.
            for (entries[i .. i + run]) |entry| {
                if (entry.page < self.verified.bit_length) self.verified.unset(entry.page);
            }
            i += run;
        }
        const wanted_length = self.offsetOf(self.header.page_count);
        if (try self.file.length() > wanted_length) {
            // The map must not reach past the end of the file, not even if
            // cutting it fails half-way.
            self.mapped_pages = @min(self.mapped_pages, self.header.page_count);
            try self.file.setLength(wanted_length);
        }
        if (self.mapping) |m| {
            self.mapped_pages = mappedPageCount(try self.file.length(), m.bytes.len, self.header.page_size);
        }
    }

    fn lessByPage(_: void, a: wal_mod.Wal.LatestEntry, b: wal_mod.Wal.LatestEntry) bool {
        return a.page < b.page;
    }

    fn appendTransaction(self: *Pager, next_header: DatabaseHeader) Error!void {
        for (self.cache.frames, 0..) |frame, i| {
            if (frame.in_use and frame.dirty) try self.writeBack(@intCast(i));
        }
        next_header.encodePage(self.scratch);
        try self.wal.append(format.header_page_number, self.scratch, next_header.page_count);
    }

    fn discardTransaction(self: *Pager) void {
        self.wal.rollback();
        // Pages read back from uncommitted frames look clean in the cache,
        // so drop everything rather than only dirty frames.
        for (self.cache.frames, 0..) |frame, i| {
            if (frame.in_use) {
                self.cache.frames[i].dirty = false;
                self.cache.discard(@intCast(i));
            }
        }
        self.header = self.committed_header;
        self.header_dirty = false;
    }

    fn handle(self: *Pager, index: FrameIndex, number: PageNumber) Page {
        return .{ .pager = self, .frame = index, .number = number };
    }

    /// Gets a frame for `number` (not yet cached), writing a dirty victim
    /// to the log first. The frame is returned pinned, with undefined bytes.
    fn claimFrame(self: *Pager, number: PageNumber) Error!FrameIndex {
        const index = try self.cache.victim();
        const frame = self.cache.frames[index];
        if (frame.in_use and frame.dirty) try self.writeBack(index);
        self.cache.install(index, number);
        return index;
    }

    /// Appends a dirty page to the log as an uncommitted frame.
    fn writeBack(self: *Pager, index: FrameIndex) Error!void {
        const frame = &self.cache.frames[index];
        const bytes = self.cache.data(index);
        format.seal(bytes);
        try self.wal.append(@intCast(frame.key), bytes, 0);
        frame.dirty = false;
    }

    /// Reads the newest version of a page: from the log if it has one,
    /// otherwise from the main file.
    fn readPage(self: *Pager, number: PageNumber, buffer: []u8) Error!void {
        if (self.wal.findLatest(number)) |frame| return self.wal.readFrame(frame, buffer);
        try self.file.readExactAt(buffer, self.offsetOf(number));
    }

    fn offsetOf(self: *const Pager, number: PageNumber) u64 {
        return @as(u64, number) * self.header.page_size;
    }

    /// Page size recorded in a valid WAL header, if any.
    fn walPageSize(wal_file: vfs.File) Error!?u32 {
        var bytes: [wal_mod.WalHeader.size]u8 = undefined;
        if (try wal_file.readAt(&bytes, 0) != bytes.len) return null;
        const header = wal_mod.WalHeader.decode(&bytes) orelse return null;
        return header.page_size;
    }
};

/// A pinned page. While a handle is alive its bytes stay in memory at the
/// same address. Call `release` exactly once.
pub const Page = struct {
    pager: *Pager,
    frame: FrameIndex,
    number: PageNumber,
    /// Set for a page served from the memory map.
    mapped: ?[*]const u8 = null,
    /// The frame belongs to the snapshot cache.
    in_snapshot: bool = false,

    /// The whole page, including the page header. Storage engines should
    /// normally use `payload`.
    pub fn bytes(self: Page) []u8 {
        // A mapped page is read-only memory; callers of getReadOnly and
        // getSnapshot promise not to write it, and a write would fault.
        if (self.mapped) |ptr| return @constCast(ptr)[0..self.pager.header.page_size];
        return self.cacheOf().data(self.frame);
    }

    /// The page after its header: the part storage engines own.
    pub fn payload(self: Page) []u8 {
        return format.payload(self.bytes());
    }

    pub fn pageType(self: Page) PageType {
        return format.PageHeader.decode(self.bytes()).page_type;
    }

    /// Records that the page changed and must be written by `commit`.
    pub fn markDirty(self: Page) void {
        std.debug.assert(self.mapped == null and !self.in_snapshot);
        self.pager.cache.markDirty(self.frame);
    }

    pub fn release(self: *Page) void {
        if (self.mapped == null) self.cacheOf().unpin(self.frame) else self.pager.mapped_views -= 1;
        self.* = undefined;
    }

    fn cacheOf(self: Page) *PageCache {
        return if (self.in_snapshot) &self.pager.snapshot_cache.? else &self.pager.cache;
    }
};

// ---------------------------------------------------------------------------
// Tests. Crash and recovery scenarios live in recovery_test.zig.

const testing = std.testing;
const MemFile = vfs.MemFile;

/// First page type available to storage engines; tests use it as a
/// stand-in for a real engine's pages.
pub const test_page_type = PageType.first_engine_type;
const small_page_size = format.min_page_size;
const small_options: Options = .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity };

/// A database and its log in memory.
pub const TestFiles = struct {
    db: MemFile,
    wal: MemFile,

    pub fn init() TestFiles {
        return .{ .db = MemFile.init(testing.allocator), .wal = MemFile.init(testing.allocator) };
    }

    pub fn deinit(self: *TestFiles) void {
        self.db.deinit();
        self.wal.deinit();
    }

    pub fn create(self: *TestFiles, options: Options) Error!Pager {
        return Pager.create(testing.allocator, self.db.file(), self.wal.file(), options);
    }

    pub fn open(self: *TestFiles, options: Options) Error!Pager {
        return Pager.open(testing.allocator, self.db.file(), self.wal.file(), options);
    }
};

pub fn fillPattern(payload: []u8, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(payload);
}

pub fn matchesPattern(payload: []const u8, seed: u64) !bool {
    const expected = try testing.allocator.alloc(u8, payload.len);
    defer testing.allocator.free(expected);
    fillPattern(expected, seed);
    return std.mem.eql(u8, expected, payload);
}

fn expectPattern(payload: []const u8, seed: u64) !void {
    try testing.expect(try matchesPattern(payload, seed));
}

fn allocateWithPattern(pager: *Pager, seed: u64) !PageNumber {
    var page = try pager.allocate(test_page_type);
    defer page.release();
    fillPattern(page.payload(), seed);
    return page.number;
}

fn expectPagePattern(pager: *Pager, number: PageNumber, seed: u64) !void {
    var page = try pager.get(number);
    defer page.release();
    try expectPattern(page.payload(), seed);
}

test "create, write, commit, reopen" {
    var files = TestFiles.init();
    defer files.deinit();

    var numbers: [3]PageNumber = undefined;
    {
        var pager = try files.create(small_options);
        defer pager.deinit();
        for (&numbers, 0..) |*number, i| number.* = try allocateWithPattern(&pager, i);
        try pager.commit();
    }

    var pager = try files.open(small_options);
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

test "a new database rejects frames of the log it replaced" {
    var files = TestFiles.init();
    defer files.deinit();
    var old_log: std.ArrayList(u8) = .empty;
    defer old_log.deinit(testing.allocator);
    {
        // The log of an older database, as `create` used to write it.
        var old = try Wal.create(testing.allocator, files.wal.file(), small_page_size, 0, true);
        defer old.deinit();
        var page: [small_page_size]u8 = undefined;
        format.initPage(&page, test_page_type, 1);
        format.seal(&page);
        try old.append(1, &page, 2);
        try old_log.appendSlice(testing.allocator, files.wal.current.items);
    }
    {
        var pager = try files.create(small_options);
        pager.deinit();
    }
    // A file system that resurrects the old frames after the truncation.
    try files.wal.file().writeAt(old_log.items[wal_mod.WalHeader.size..], wal_mod.WalHeader.size);
    var pager = try files.open(small_options);
    defer pager.deinit();
    try testing.expectEqual(@as(PageNumber, 1), pager.pageCount());
    try testing.expectEqual(@as(u32, 0), pager.walFrames());
}

test "commits live in the log until a checkpoint copies them" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(.{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity, .autocheckpoint_frames = 0 });
    defer pager.deinit();

    const seed = 5;
    const number = try allocateWithPattern(&pager, seed);
    const main_length = try files.db.file().length();
    try pager.commit();
    // Page and header frame are in the log; the main file is untouched.
    try testing.expectEqual(main_length, try files.db.file().length());
    try testing.expect(pager.walFrames() > 0);

    try pager.checkpoint();
    try testing.expectEqual(@as(u32, 0), pager.walFrames());
    try testing.expectEqual(@as(u64, wal_mod.WalHeader.size), try files.wal.file().length());
    try testing.expectEqual(@as(u64, pager.pageCount()) * small_page_size, try files.db.file().length());
    try expectPagePattern(&pager, number, seed);
}

test "uncommitted changes are invisible after reopen" {
    var files = TestFiles.init();
    defer files.deinit();
    const kept_seed = 1;
    const lost_seed = 2;
    var kept: PageNumber = undefined;
    {
        var pager = try files.create(small_options);
        defer pager.deinit();
        kept = try allocateWithPattern(&pager, kept_seed);
        try pager.commit();
        // Enough uncommitted pages to force some into the log.
        var i: u32 = 0;
        while (i < cache_mod.min_capacity * 2) : (i += 1) _ = try allocateWithPattern(&pager, lost_seed);
        try testing.expect(pager.wal.hasPending());
    }
    var pager = try files.open(small_options);
    defer pager.deinit();
    try testing.expectEqual(kept + 1, pager.pageCount());
    try expectPagePattern(&pager, kept, kept_seed);
}

test "rollback restores the committed state, including evicted pages" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();

    const old_seed = 10;
    const new_seed = 20;
    const number = try allocateWithPattern(&pager, old_seed);
    try pager.commit();
    const committed_count = pager.pageCount();

    {
        var page = try pager.get(number);
        defer page.release();
        fillPattern(page.payload(), new_seed);
        page.markDirty();
    }
    var i: u32 = 0;
    while (i < cache_mod.min_capacity * 2) : (i += 1) _ = try allocateWithPattern(&pager, new_seed);
    try pager.free(number);

    try pager.rollback();
    try testing.expect(!pager.hasChanges());
    try testing.expectEqual(committed_count, pager.pageCount());
    try testing.expectEqual(@as(u32, 0), pager.freePageCount());
    try expectPagePattern(&pager, number, old_seed);

    // The pager keeps working after a rollback.
    const after = try allocateWithPattern(&pager, new_seed);
    try pager.commit();
    try expectPagePattern(&pager, after, new_seed);
}

test "rollback discards pages re-read from uncommitted log frames" {
    // Regression: a dirty page evicted to the log and read back is clean in
    // the cache but holds uncommitted bytes; rollback must drop it too.
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();

    const old_seed = 30;
    const new_seed = 31;
    const filler_seed = 32;
    const number = try allocateWithPattern(&pager, old_seed);
    try pager.commit();
    {
        var page = try pager.get(number);
        defer page.release();
        fillPattern(page.payload(), new_seed);
        page.markDirty();
    }
    // Push the dirty page out of the cache into an uncommitted frame...
    var i: u32 = 0;
    while (i < cache_mod.min_capacity * 2) : (i += 1) _ = try allocateWithPattern(&pager, filler_seed);
    try testing.expect(pager.cache.lookup(number) == null);
    // ...and read it back: now cached, clean, uncommitted.
    try expectPagePattern(&pager, number, new_seed);

    try pager.rollback();
    try expectPagePattern(&pager, number, old_seed);
}

test "commit, rollback and checkpoint refuse pinned pages or open transactions" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();

    var page = try pager.allocate(test_page_type);
    try testing.expectError(error.PagePinned, pager.commit());
    try testing.expectError(error.PagePinned, pager.rollback());
    page.release();
    try testing.expectError(error.TransactionActive, pager.checkpoint());
    try pager.commit();
    try pager.checkpoint();
}

test "automatic checkpoint keeps the log bounded" {
    var files = TestFiles.init();
    defer files.deinit();
    const threshold = 6;
    var pager = try files.create(.{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity, .autocheckpoint_frames = threshold });
    defer pager.deinit();

    const commits = 20;
    var numbers: [commits]PageNumber = undefined;
    for (&numbers, 0..) |*number, i| {
        number.* = try allocateWithPattern(&pager, i);
        try pager.commit();
        try testing.expect(pager.walFrames() < threshold);
    }
    try testing.expectEqual(@as(?Error, null), pager.last_checkpoint_error);
    for (numbers, 0..) |number, i| try expectPagePattern(&pager, number, i);
}

test "a failed automatic checkpoint does not fail the commit" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(.{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity, .autocheckpoint_frames = 1 });
    defer pager.deinit();

    const seed = 3;
    const number = try allocateWithPattern(&pager, seed);
    files.db.faults.fail_writes_after = files.db.stats.writes;
    try pager.commit();
    try testing.expectEqual(@as(?Error, error.InputOutput), pager.last_checkpoint_error);
    files.db.faults = .{};
    try pager.checkpoint();
    try testing.expectEqual(@as(?Error, null), pager.last_checkpoint_error);
    try expectPagePattern(&pager, number, seed);
}

test "a commit that fails before its commit frame is rolled back" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();

    const old_seed = 1;
    const number = try allocateWithPattern(&pager, old_seed);
    try pager.commit();
    const committed_count = pager.pageCount();

    _ = try allocateWithPattern(&pager, old_seed + 1);
    files.wal.faults.fail_writes_after = files.wal.stats.writes;
    try testing.expectError(error.InputOutput, pager.commit());
    files.wal.faults = .{};
    try testing.expect(!pager.hasChanges());
    try testing.expectEqual(committed_count, pager.pageCount());
    try expectPagePattern(&pager, number, old_seed);
}

test "OsFile-backed pager persists across reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const name = "pager.zite";
    const wal_name = name ++ wal_mod.file_suffix;
    const seed = 7;
    var number: PageNumber = undefined;
    {
        var db = try vfs.OsFile.open(io, tmp.dir, name, .{ .mode = .create_new });
        defer db.close();
        var log = try vfs.OsFile.open(io, tmp.dir, wal_name, .{ .mode = .open_or_create, .lock = false });
        defer log.close();
        var pager = try Pager.create(testing.allocator, db.file(), log.file(), .{});
        defer pager.deinit();
        number = try allocateWithPattern(&pager, seed);
        try pager.commit();
    }
    var db = try vfs.OsFile.open(io, tmp.dir, name, .{ .mode = .open_existing });
    defer db.close();
    var log = try vfs.OsFile.open(io, tmp.dir, wal_name, .{ .mode = .open_or_create, .lock = false });
    defer log.close();
    var pager = try Pager.open(testing.allocator, db.file(), log.file(), .{});
    defer pager.deinit();
    try expectPagePattern(&pager, number, seed);
}

test "freed pages are reused before the file grows" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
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
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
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
        var files = TestFiles.init();
        defer files.deinit();
        var head: PageNumber = undefined;
        {
            var pager = try files.create(small_options);
            defer pager.deinit();
            var pages: [2]PageNumber = undefined;
            for (&pages) |*number| {
                var page = try pager.allocate(test_page_type);
                number.* = page.number;
                page.release();
            }
            // A page in use at the end, so the checkpoint cuts nothing off.
            _ = try allocateWithPattern(&pager, 0);
            // Freelist: pages[1] -> pages[0] -> end (two entries).
            try pager.free(pages[0]);
            try pager.free(pages[1]);
            head = pages[1];
            try pager.commit();
            try pager.checkpoint();
        }
        // Damage the head page's link in the main file and re-seal it, so
        // only the freelist logic can notice.
        const buffer = try testing.allocator.alloc(u8, small_page_size);
        defer testing.allocator.free(buffer);
        try files.db.file().readExactAt(buffer, @as(u64, head) * small_page_size);
        format.FreelistPage.setNext(buffer, switch (damage) {
            .link_past_end => 1000,
            .chain_too_short => format.null_page,
        });
        format.seal(buffer);
        try files.db.file().writeAt(buffer, @as(u64, head) * small_page_size);

        var pager = try files.open(small_options);
        defer pager.deinit();
        const count_before = pager.freePageCount();
        try testing.expectError(error.CorruptFreelist, pager.allocate(test_page_type));
        try testing.expectEqual(count_before, pager.freePageCount());
        try testing.expectEqual(head, pager.header.freelist_head);
        try testing.expectEqual(@as(u32, 0), pager.cache.pinnedCount());
    }
}

test "get rejects page 0 and pages past the end" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();
    try testing.expectError(error.PageOutOfRange, pager.get(format.header_page_number));
    try testing.expectError(error.PageOutOfRange, pager.get(pager.pageCount()));
}

test "create and open validate their inputs" {
    var files = TestFiles.init();
    defer files.deinit();
    try testing.expectError(error.InvalidOptions, files.create(.{ .page_size = small_page_size + 1 }));
    try testing.expectError(error.InvalidOptions, files.create(.{ .cache_pages = cache_mod.min_capacity - 1 }));
    try testing.expectError(error.NotADatabase, files.open(.{}));

    try files.db.file().writeAt("this is not a database file, it is just some text.......................", 0);
    try testing.expectError(error.FileNotEmpty, files.create(.{}));
    try testing.expectError(error.NotADatabase, files.open(.{}));
}

test "open detects a damaged header page the log cannot replace" {
    var files = TestFiles.init();
    defer files.deinit();
    {
        var pager = try files.create(small_options);
        defer pager.deinit();
        _ = try allocateWithPattern(&pager, 1);
        try pager.commit();
        try pager.checkpoint();
    }
    // Flip a byte past the probe region: decode succeeds, checksum fails.
    var original: [1]u8 = undefined;
    const damaged_offset = small_page_size - 1;
    try files.db.file().readExactAt(&original, damaged_offset);
    try files.db.file().writeAt(&.{original[0] ^ 1}, damaged_offset);
    try testing.expectError(error.ChecksumMismatch, files.open(small_options));
    try files.db.file().writeAt(&original, damaged_offset);

    // A main file shorter than the header claims, with an empty log.
    try files.db.file().setLength(small_page_size);
    var pager = try files.open(small_options);
    defer pager.deinit();
    try testing.expectError(error.ShortRead, pager.get(1));
}

test "a damaged main header is replaced by the log's copy" {
    var files = TestFiles.init();
    defer files.deinit();
    const seed = 4;
    var number: PageNumber = undefined;
    {
        var pager = try files.create(.{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity, .autocheckpoint_frames = 0 });
        defer pager.deinit();
        number = try allocateWithPattern(&pager, seed);
        try pager.commit();
    }
    // Wreck the main file's header entirely; the log has a newer one.
    const junk: [small_page_size]u8 = @splat(0xab);
    try files.db.file().writeAt(&junk, 0);
    var pager = try files.open(small_options);
    defer pager.deinit();
    try expectPagePattern(&pager, number, seed);
}

test "reading a corrupted data page fails instead of returning garbage" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();
    const number = try allocateWithPattern(&pager, 1);
    try pager.commit();
    try pager.checkpoint();

    // Drop the cached copy by filling the cache with other pages.
    var i: u32 = 0;
    while (i < cache_mod.min_capacity) : (i += 1) _ = try allocateWithPattern(&pager, 2);
    try pager.commit();
    try pager.checkpoint();
    try files.db.file().writeAt(&.{0xee}, @as(u64, number) * small_page_size + format.PageHeader.size);
    try testing.expectError(error.ChecksumMismatch, pager.get(number));

    // A page written at the wrong offset is reported as misdirected.
    const buffer = try testing.allocator.alloc(u8, small_page_size);
    defer testing.allocator.free(buffer);
    format.initPage(buffer, test_page_type, number + 1);
    format.seal(buffer);
    try files.db.file().writeAt(buffer, @as(u64, number) * small_page_size);
    try testing.expectError(error.MisdirectedPage, pager.get(number));
}

test "I/O errors propagate and leave the pager usable" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();

    _ = try allocateWithPattern(&pager, 1);
    files.wal.faults.fail_syncs_after = files.wal.stats.syncs;
    // The commit frame is written, the sync fails: committed, durability
    // unknown.
    try testing.expectError(error.InputOutput, pager.commit());
    files.wal.faults = .{};
    try testing.expect(!pager.hasChanges());

    _ = try allocateWithPattern(&pager, 2);
    try pager.commit();
    files.db.faults.fail_syncs_after = files.db.stats.syncs;
    try testing.expectError(error.InputOutput, pager.checkpoint());
    files.db.faults = .{};
    try pager.checkpoint();
}

test "pinning every frame reports CacheFull" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();

    var pages: [cache_mod.min_capacity]Page = undefined;
    for (&pages) |*page| page.* = try pager.allocate(test_page_type);
    try testing.expectError(error.CacheFull, pager.allocate(test_page_type));
    for (&pages) |*page| page.release();
}

/// Model-based test: random allocate/write/free/commit/rollback/checkpoint/
/// reopen sequences against an in-memory model, with a tiny cache to force
/// evictions into the log.
fn runModelTest(random: std.Random, operations: u32) !void {
    var files = TestFiles.init();
    defer files.deinit();
    const autocheckpoint = 12;
    const options: Options = .{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity, .autocheckpoint_frames = autocheckpoint };
    var pager = try files.create(options);
    var pager_open = true;
    defer if (pager_open) pager.deinit();

    // Live page number -> seed of the pattern it should hold.
    var model: std.AutoArrayHashMapUnmanaged(PageNumber, u64) = .empty;
    defer model.deinit(testing.allocator);
    var committed: std.AutoArrayHashMapUnmanaged(PageNumber, u64) = .empty;
    defer committed.deinit(testing.allocator);

    const Operation = enum { allocate, rewrite, free, commit, rollback, checkpoint, reopen };
    var step: u32 = 0;
    while (step < operations) : (step += 1) {
        switch (random.enumValue(Operation)) {
            .allocate => {
                const seed = random.int(u64);
                try model.put(testing.allocator, try allocateWithPattern(&pager, seed), seed);
            },
            .rewrite => if (model.count() > 0) {
                const index = random.uintLessThan(usize, model.count());
                var page = try pager.get(model.keys()[index]);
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
            .commit => {
                try pager.commit();
                committed.deinit(testing.allocator);
                committed = try model.clone(testing.allocator);
            },
            .rollback => {
                try pager.rollback();
                model.deinit(testing.allocator);
                model = try committed.clone(testing.allocator);
            },
            .checkpoint => {
                try pager.commit();
                committed.deinit(testing.allocator);
                committed = try model.clone(testing.allocator);
                try pager.checkpoint();
            },
            .reopen => {
                // Uncommitted work is lost on reopen.
                pager.deinit();
                pager_open = false;
                pager = try files.open(options);
                pager_open = true;
                model.deinit(testing.allocator);
                model = try committed.clone(testing.allocator);
            },
        }
        // Every page is either live or on the freelist.
        try testing.expectEqual(pager.pageCount() - 1, @as(u32, @intCast(model.count())) + pager.freePageCount());
    }

    var it = model.iterator();
    while (it.next()) |entry| try expectPagePattern(&pager, entry.key_ptr.*, entry.value_ptr.*);
}

test "model test: random operations with evictions, rollbacks and reopens" {
    const seeds = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const operations_per_seed = 400;
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        try runModelTest(prng.random(), operations_per_seed);
    }
}

/// Allocates `count` consecutive pages. Page `i` of `numbers` holds the
/// pattern for seed `i`.
fn allocateMany(pager: *Pager, numbers: []PageNumber) !void {
    for (numbers, 0..) |*number, seed| number.* = try allocateWithPattern(pager, seed);
}

test "a checkpoint cuts free pages off the end of the file" {
    var files = TestFiles.init();
    defer files.deinit();
    const live_pages = 3;
    var numbers: [live_pages + 6]PageNumber = undefined;
    {
        var pager = try files.create(small_options);
        defer pager.deinit();
        try allocateMany(&pager, &numbers);
        try pager.commit();
        try pager.checkpoint();
        try testing.expectEqual(@as(u64, 1 + numbers.len) * small_page_size, try files.db.file().length());

        // Free pages in the middle stay; those at the end go. The freelist
        // order mixes both, so links have to be repaired.
        for ([_]usize{ 8, 1, 5, 7, 0, 3, 6, 4 }) |i| try pager.free(numbers[i]);
        try pager.commit();
        try testing.expectEqual(@as(PageNumber, 1 + numbers.len), pager.pageCount());
        try pager.checkpoint();
        try testing.expectEqual(@as(PageNumber, 1 + live_pages), pager.pageCount());
        try testing.expectEqual(@as(u32, 2), pager.freePageCount());
        try testing.expectEqual(@as(u32, 0), pager.walFrames());
        try testing.expectEqual(@as(u64, 1 + live_pages) * small_page_size, try files.db.file().length());
    }

    var pager = try files.open(small_options);
    defer pager.deinit();
    try expectPagePattern(&pager, numbers[2], 2);
    // The rest of the freelist works, and after it the file grows again
    // over the pages that were cut.
    try testing.expectEqual(numbers[0], try allocateWithPattern(&pager, 10));
    try testing.expectEqual(numbers[1], try allocateWithPattern(&pager, 11));
    try testing.expectEqual(numbers[3], try allocateWithPattern(&pager, 12));
    try pager.commit();
    try pager.checkpoint();
    try expectPagePattern(&pager, numbers[2], 2);
    try expectPagePattern(&pager, numbers[3], 12);
}

test "a checkpoint can cut every page but the header" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();
    var numbers: [2 * cache_mod.min_capacity]PageNumber = undefined;
    try allocateMany(&pager, &numbers);
    try pager.commit();
    for (numbers) |number| try pager.free(number);
    try pager.commit();
    try pager.checkpoint();
    try testing.expectEqual(@as(PageNumber, 1), pager.pageCount());
    try testing.expectEqual(@as(u32, 0), pager.freePageCount());
    try testing.expectEqual(@as(u64, small_page_size), try files.db.file().length());
    try testing.expectEqual(numbers[0], try allocateWithPattern(&pager, 1));
}

test "a damaged freelist cuts nothing and does not stop a checkpoint" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(small_options);
    defer pager.deinit();
    var numbers: [4]PageNumber = undefined;
    try allocateMany(&pager, &numbers);
    for (numbers[1..]) |number| try pager.free(number);
    // A page linked to itself: the chain never ends.
    {
        var page = try pager.get(numbers[2]);
        defer page.release();
        format.FreelistPage.setNext(page.bytes(), numbers[2]);
        page.markDirty();
    }
    try pager.commit();
    const count_before = pager.pageCount();
    try pager.checkpoint();
    try testing.expectEqual(@as(u32, 0), pager.walFrames());
    try testing.expectEqual(count_before, pager.pageCount());
    try testing.expectEqual(@as(u32, 3), pager.freePageCount());
    try expectPagePattern(&pager, numbers[0], 0);
}

test "a failed cut leaves the database whole and the next checkpoint finishes it" {
    const Fault = enum { log_write, log_sync, main_write };
    for ([_]Fault{ .log_write, .log_sync, .main_write }) |fault| {
        var files = TestFiles.init();
        defer files.deinit();
        var options = small_options;
        options.synchronous = .normal;
        var numbers: [6]PageNumber = undefined;
        {
            var pager = try files.create(options);
            defer pager.deinit();
            try allocateMany(&pager, &numbers);
            for (numbers[1..]) |number| try pager.free(number);
            try pager.commit();
            switch (fault) {
                .log_write => files.wal.faults.fail_writes_after = files.wal.stats.writes,
                .log_sync => files.wal.faults.fail_syncs_after = files.wal.stats.syncs,
                .main_write => files.db.faults.fail_writes_after = files.db.stats.writes,
            }
            try testing.expectError(error.InputOutput, pager.checkpoint());
            files.wal.faults = .{};
            files.db.faults = .{};
            try testing.expect(!pager.hasChanges());
            try expectPagePattern(&pager, numbers[0], 0);
        }
        var pager = try files.open(options);
        defer pager.deinit();
        try expectPagePattern(&pager, numbers[0], 0);
        try pager.checkpoint();
        try testing.expectEqual(@as(PageNumber, 2), pager.pageCount());
        try testing.expectEqual(@as(u64, 2 * small_page_size), try files.db.file().length());
        try expectPagePattern(&pager, numbers[0], 0);
    }
}

const test_map_size: usize = 1 << 20;

fn evictCache(pager: *Pager) !void {
    var i: u32 = 0;
    while (i < cache_mod.min_capacity) : (i += 1) _ = try allocateWithPattern(pager, 2);
    try pager.commit();
    try pager.checkpoint();
}

test "read-only pages come from the memory map, and the log still wins" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db = try vfs.OsFile.open(testing.io, tmp.dir, "db", .{ .mode = .create_new });
    defer db.close();
    var log = try vfs.OsFile.open(testing.io, tmp.dir, "db-wal", .{ .mode = .open_or_create, .lock = false });
    defer log.close();
    var options = small_options;
    options.mmap_size = test_map_size;
    var pager = try Pager.create(testing.allocator, db.file(), log.file(), options);
    defer pager.deinit();

    const first_seed = 7;
    const second_seed = 8;
    const number = try allocateWithPattern(&pager, first_seed);
    try pager.commit();
    {
        // Only in the log so far: served through the cache.
        var page = try pager.getReadOnly(number);
        defer page.release();
        try testing.expect(page.mapped == null);
        try expectPattern(page.payload(), first_seed);
    }
    try pager.checkpoint();
    try evictCache(&pager);
    {
        var page = try pager.getReadOnly(number);
        defer page.release();
        try testing.expect(page.mapped != null);
        try expectPattern(page.payload(), first_seed);
    }
    {
        var page = try pager.get(number);
        fillPattern(page.payload(), second_seed);
        page.markDirty();
        page.release();
    }
    try pager.commit();
    try evictCache(&pager);
    {
        // Checkpointed: the map shows the new bytes, verified again.
        var page = try pager.getReadOnly(number);
        defer page.release();
        try expectPattern(page.payload(), second_seed);
    }
    // Corruption written after the last read is caught on the next first
    // read after a checkpoint rewrote the page.
    {
        var page = try pager.get(number);
        fillPattern(page.payload(), first_seed);
        page.markDirty();
        page.release();
    }
    try pager.commit();
    try evictCache(&pager);
    try db.file().writeAt(&.{0xee}, @as(u64, number) * small_page_size + format.PageHeader.size);
    try testing.expectError(error.ChecksumMismatch, pager.getReadOnly(number));
}

test "the memory map follows a file that shrinks and grows again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db = try vfs.OsFile.open(testing.io, tmp.dir, "db", .{ .mode = .create_new });
    defer db.close();
    var log = try vfs.OsFile.open(testing.io, tmp.dir, "db-wal", .{ .mode = .open_or_create, .lock = false });
    defer log.close();
    var options = small_options;
    options.mmap_size = test_map_size;
    var pager = try Pager.create(testing.allocator, db.file(), log.file(), options);
    defer pager.deinit();

    // Enough pages that the cut removes whole pages of the operating system.
    const numbers = try testing.allocator.alloc(PageNumber, 256);
    defer testing.allocator.free(numbers);
    try allocateMany(&pager, numbers);
    try pager.commit();
    try pager.checkpoint();
    try testing.expectEqual(pager.pageCount(), pager.mapped_pages);

    for (numbers[1..]) |number| try pager.free(number);
    try pager.commit();
    try pager.checkpoint();
    try testing.expectEqual(@as(u32, 2), pager.mapped_pages);
    try testing.expectError(error.PageOutOfRange, pager.getReadOnly(numbers[1]));

    try allocateMany(&pager, numbers[1..]);
    try pager.commit();
    try pager.checkpoint();
    for (numbers[1..], 0..) |number, seed| {
        var page = try pager.getReadOnly(number);
        defer page.release();
        try expectPattern(page.payload(), seed);
    }
}

test "checkpoint refuses to run while a page is pinned" {
    var files = TestFiles.init();
    defer files.deinit();
    var pager = try files.create(.{ .page_size = small_page_size, .cache_pages = cache_mod.min_capacity, .autocheckpoint_frames = 0 });
    defer pager.deinit();

    const number = try allocateWithPattern(&pager, 7);
    try pager.commit();

    var pinned = try pager.get(number);
    defer pinned.release();
    try testing.expectError(error.PagePinned, pager.checkpoint());
}

fn overwrite(pager: *Pager, number: PageNumber, seed: u64) !void {
    var page = try pager.get(number);
    defer page.release();
    fillPattern(page.payload(), seed);
    page.markDirty();
}

fn expectSnapshotPattern(pager: *Pager, snapshot: Snapshot, number: PageNumber, seed: u64) !void {
    var page = try pager.getSnapshot(snapshot, number);
    defer page.release();
    try expectPattern(page.payload(), seed);
}

test "a snapshot keeps its version of a page through changes, spills, commits and rollbacks" {
    var files = TestFiles.init();
    defer files.deinit();
    var options = small_options;
    options.autocheckpoint_frames = 1;
    var pager = try files.create(options);
    defer pager.deinit();

    const number = try allocateWithPattern(&pager, 1);
    try pager.commit(); // checkpointed: the main file has version 1
    const main_version = pager.beginSnapshot();
    try testing.expectEqual(@as(u32, 0), pager.walFrames());
    var held = try pager.getSnapshot(main_version, number);

    try overwrite(&pager, number, 2);
    try expectPattern(held.payload(), 1);
    try expectSnapshotPattern(&pager, main_version, number, 1);
    try pager.commit();
    const log_version = pager.beginSnapshot();
    const unread = pager.beginSnapshot();
    try overwrite(&pager, number, 3);
    try expectSnapshotPattern(&pager, log_version, number, 2); // first read, with version 3 in the cache
    // More pages than the cache holds: the change goes to the log uncommitted.
    var last: PageNumber = undefined;
    for (0..cache_mod.min_capacity * 2) |i| last = try allocateWithPattern(&pager, 100 + i);
    try testing.expect(pager.wal.hasPending());
    try expectSnapshotPattern(&pager, log_version, number, 2);
    try testing.expectError(error.PageOutOfRange, pager.getSnapshot(log_version, last));
    try pager.rollback();
    try overwrite(&pager, number, 4);
    try pager.commit();

    try expectPattern(held.payload(), 1);
    held.release();
    try expectSnapshotPattern(&pager, main_version, number, 1);
    // Drop what the readers cached: version 2 must come from the log although the cache has version 4.
    pager.snapshot_cache.?.clear();
    try expectPagePattern(&pager, number, 4);
    try expectSnapshotPattern(&pager, unread, number, 2);
    for ([_]Snapshot{ main_version, log_version, unread }) |snapshot| pager.endSnapshot(snapshot);
}

test "checkpoints wait for snapshots, and the next snapshot reads the new versions" {
    var files = TestFiles.init();
    defer files.deinit();
    var options = small_options;
    options.autocheckpoint_frames = 1;
    var pager = try files.create(options);
    defer pager.deinit();

    const number = try allocateWithPattern(&pager, 1);
    try pager.commit();
    const checkpoints = pager.checkpoint_count;
    const old = pager.beginSnapshot();
    try overwrite(&pager, number, 2);
    try pager.commit();
    try expectSnapshotPattern(&pager, old, number, 1);
    try testing.expectEqual(checkpoints, pager.checkpoint_count);
    try testing.expectEqual(@as(?Error, null), pager.last_checkpoint_error);
    try testing.expectError(error.SnapshotActive, pager.checkpoint());
    pager.endSnapshot(old);

    // Same page number and, after the checkpoint, the same log frame again.
    const in_log = pager.beginSnapshot();
    try expectSnapshotPattern(&pager, in_log, number, 2);
    pager.endSnapshot(in_log);
    try pager.checkpoint();
    const in_main = pager.beginSnapshot();
    try expectSnapshotPattern(&pager, in_main, number, 2);
    try overwrite(&pager, number, 3);
    try pager.commit();
    const reused_frame = pager.beginSnapshot();
    try expectSnapshotPattern(&pager, reused_frame, number, 3);
    try expectSnapshotPattern(&pager, in_main, number, 2);
    pager.endSnapshot(in_main);
    pager.endSnapshot(reused_frame);
    try overwrite(&pager, number, 4);
    try pager.commit();
    try testing.expectEqual(checkpoints + 2, pager.checkpoint_count);
}

test "a checkpoint cannot overwrite a page in use by a mapped view" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db = try vfs.OsFile.open(testing.io, tmp.dir, "db", .{ .mode = .create_new });
    defer db.close();
    var log = try vfs.OsFile.open(testing.io, tmp.dir, "db-wal", .{ .mode = .open_or_create, .lock = false });
    defer log.close();
    var options = small_options;
    options.mmap_size = test_map_size;
    options.autocheckpoint_frames = 1;
    var pager = try Pager.create(testing.allocator, db.file(), log.file(), options);
    defer pager.deinit();

    const number = try allocateWithPattern(&pager, 1);
    try pager.commit();
    try evictCache(&pager);
    for ([_]bool{ true, false }, [_]u64{ 2, 3 }) |through_snapshot, seed| {
        try evictCache(&pager);
        const snapshot = pager.beginSnapshot();
        var view = if (through_snapshot) try pager.getSnapshot(snapshot, number) else try pager.getReadOnly(number);
        try testing.expect(view.mapped != null);
        pager.endSnapshot(snapshot);

        const checkpoints = pager.checkpoint_count;
        try overwrite(&pager, number, seed);
        try pager.commit();
        try testing.expectEqual(checkpoints, pager.checkpoint_count);
        try testing.expectError(error.PagePinned, pager.checkpoint());
        try expectPattern(view.payload(), seed - 1);
        view.release();
        try pager.checkpoint();
    }
}
