//! Virtual file layer.
//!
//! Every byte Zite reads or writes goes through `File`, a small interface
//! with positional reads and writes, sync, and length control. Two
//! implementations ship:
//!
//! * `OsFile`: a real file on disk, opened with an exclusive advisory lock.
//! * `MemFile`: an in-memory file for tests. It tracks which writes have
//!   been synced, can simulate a power loss (dropping or tearing unsynced
//!   writes at sector granularity), and can inject I/O errors.
//!
//! Upper layers (pager, WAL) only see `File`, so every crash and fault test
//! runs the production code paths unchanged.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// Errors any `File` operation can return. Implementation-specific errors
/// are folded into this set so upper layers handle one closed set.
pub const Error = error{
    /// The device or file system reported a failure, or a fault was injected.
    InputOutput,
    /// The file system is full or a quota was exceeded.
    NoSpaceLeft,
    /// The file would exceed the maximum size the file system supports.
    FileTooBig,
    /// The operation is not permitted on this file.
    AccessDenied,
    /// The operation was canceled by the `Io` implementation.
    Canceled,
    /// An allocation needed by the implementation failed.
    OutOfMemory,
};

/// A read-only shared memory map of a file. The map may be larger than the
/// file; touching bytes past the end of the file faults, so callers only
/// read ranges they know the file covers. Writes through `File.writeAt`
/// are visible through the map (unified buffer cache on macOS and Linux).
pub const Mapping = struct {
    bytes: []align(std.heap.page_size_min) const u8,

    pub fn unmap(self: Mapping) void {
        std.posix.munmap(self.bytes);
    }
};

/// Interface for a random-access file. Cheap to copy: a pointer plus a
/// vtable.
pub const File = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Reads up to `buffer.len` bytes at `offset`. Returns the number of
        /// bytes read; fewer than requested means end of file.
        readAt: *const fn (ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize,
        /// Writes all of `bytes` at `offset`, extending the file if needed.
        writeAt: *const fn (ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void,
        /// Makes every completed write durable.
        sync: *const fn (ptr: *anyopaque) Error!void,
        /// Returns the current length in bytes.
        length: *const fn (ptr: *anyopaque) Error!u64,
        /// Truncates or zero-extends the file to `new_length` bytes.
        setLength: *const fn (ptr: *anyopaque, new_length: u64) Error!void,
        /// Fills `buffer` with random bytes, for values that must differ
        /// from what a file held before (the log's salt).
        random: *const fn (ptr: *anyopaque, buffer: []u8) void,
        /// Maps the first `length` bytes read-only, or returns null if
        /// the file cannot be mapped (in-memory files, unsupported systems).
        map: ?*const fn (ptr: *anyopaque, length: usize) ?Mapping = null,
    };

    /// See `VTable.map`.
    pub fn map(file: File, map_length: usize) ?Mapping {
        const map_fn = file.vtable.map orelse return null;
        return map_fn(file.ptr, map_length);
    }

    pub fn readAt(file: File, buffer: []u8, offset: u64) Error!usize {
        return file.vtable.readAt(file.ptr, buffer, offset);
    }

    /// Reads exactly `buffer.len` bytes or returns `error.ShortRead`.
    pub fn readExactAt(file: File, buffer: []u8, offset: u64) (Error || error{ShortRead})!void {
        const read = try file.readAt(buffer, offset);
        if (read != buffer.len) return error.ShortRead;
    }

    pub fn writeAt(file: File, bytes: []const u8, offset: u64) Error!void {
        return file.vtable.writeAt(file.ptr, bytes, offset);
    }

    pub fn sync(file: File) Error!void {
        return file.vtable.sync(file.ptr);
    }

    pub fn length(file: File) Error!u64 {
        return file.vtable.length(file.ptr);
    }

    pub fn setLength(file: File, new_length: u64) Error!void {
        return file.vtable.setLength(file.ptr, new_length);
    }

    /// See `VTable.random`.
    pub fn random(file: File, buffer: []u8) void {
        file.vtable.random(file.ptr, buffer);
    }
};

/// Folds any error from `std.Io` into `Error`.
fn mapIoError(err: anyerror) Error {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => error.NoSpaceLeft,
        error.FileTooBig => error.FileTooBig,
        error.AccessDenied, error.PermissionDenied, error.NotOpenForWriting, error.NotOpenForReading => error.AccessDenied,
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.InputOutput,
    };
}

/// A file on disk.
///
/// The file is opened read-write with an exclusive advisory lock taken
/// without blocking: a second opener (another process, or another `OsFile`
/// in this process) gets `error.DatabaseLocked`. Multi-process access is an
/// open question in docs/plan.md; until it is decided, one opener per file
/// is the safe default.
pub const OsFile = struct {
    io: Io,
    handle: Io.File,

    pub const OpenMode = enum {
        /// Create the file; fail with `error.PathAlreadyExists` if it exists.
        create_new,
        /// Open an existing file; fail with `error.FileNotFound` if missing.
        open_existing,
        /// Open the file, creating it empty if it does not exist. Used for
        /// side files such as the WAL.
        open_or_create,
    };

    pub const OpenOptions = struct {
        mode: OpenMode,
        /// Take an exclusive, non-blocking advisory lock. The main database
        /// file is locked; side files rely on that lock.
        lock: bool = true,
    };

    pub const OpenError = Error || error{ DatabaseLocked, FileNotFound, PathAlreadyExists, IsDir };

    pub fn open(io: Io, dir: Io.Dir, sub_path: []const u8, options: OpenOptions) OpenError!OsFile {
        const lock: Io.File.Lock = if (options.lock) .exclusive else .none;
        const handle = switch (options.mode) {
            .create_new, .open_or_create => dir.createFile(io, sub_path, .{
                .read = true,
                .truncate = false,
                .exclusive = options.mode == .create_new,
                .lock = lock,
                .lock_nonblocking = true,
            }),
            .open_existing => dir.openFile(io, sub_path, .{
                .mode = .read_write,
                .allow_directory = false,
                .lock = lock,
                .lock_nonblocking = true,
            }),
        } catch |err| return switch (@as(anyerror, err)) {
            error.WouldBlock => error.DatabaseLocked,
            error.FileNotFound => error.FileNotFound,
            error.PathAlreadyExists => error.PathAlreadyExists,
            error.IsDir => error.IsDir,
            else => mapIoError(err),
        };
        return .{ .io = io, .handle = handle };
    }

    pub fn close(self: *OsFile) void {
        self.handle.close(self.io);
        self.* = undefined;
    }

    pub fn file(self: *OsFile) File {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: File.VTable = .{
        .readAt = readAt,
        .writeAt = writeAt,
        .sync = sync,
        .length = length,
        .setLength = setLength,
        .random = random,
        .map = mapFile,
    };

    fn mapFile(ptr: *anyopaque, map_length: usize) ?Mapping {
        if (comptime builtin.os.tag == .windows) return null;
        const self = fromPtr(ptr);
        const bytes = std.posix.mmap(null, map_length, .{ .READ = true }, .{ .TYPE = .SHARED }, self.handle.handle, 0) catch return null;
        return .{ .bytes = bytes };
    }

    fn fromPtr(ptr: *anyopaque) *OsFile {
        return @ptrCast(@alignCast(ptr));
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize {
        const self = fromPtr(ptr);
        return self.handle.readPositionalAll(self.io, buffer, offset) catch |err| mapIoError(err);
    }

    fn writeAt(ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void {
        const self = fromPtr(ptr);
        self.handle.writePositionalAll(self.io, bytes, offset) catch |err| return mapIoError(err);
    }

    fn sync(ptr: *anyopaque) Error!void {
        const self = fromPtr(ptr);
        // On Apple platforms fsync only hands data to the drive, which may
        // keep it in a volatile cache; F_FULLFSYNC asks the drive to write
        // it to stable storage. Fall back to fsync where the file system
        // does not support it.
        if (comptime builtin.os.tag.isDarwin()) {
            if (std.c.fcntl(self.handle.handle, std.c.F.FULLFSYNC) == 0) return;
        }
        self.handle.sync(self.io) catch |err| return mapIoError(err);
    }

    fn length(ptr: *anyopaque) Error!u64 {
        const self = fromPtr(ptr);
        return self.handle.length(self.io) catch |err| mapIoError(err);
    }

    fn setLength(ptr: *anyopaque, new_length: u64) Error!void {
        const self = fromPtr(ptr);
        self.handle.setLength(self.io, new_length) catch |err| return mapIoError(err);
    }

    fn random(ptr: *anyopaque, buffer: []u8) void {
        fromPtr(ptr).io.random(buffer);
    }
};

/// An in-memory file that models durability, for crash and fault tests.
///
/// `MemFile` keeps two images: `current` (what reads see) and `durable`
/// (what survives a power loss). `sync` copies `current` to `durable`.
/// `crash` rebuilds `current` from `durable` plus a chosen subset of the
/// writes made since the last sync, at `sector_size` granularity, which
/// models torn writes the way real disks produce them.
pub const MemFile = struct {
    allocator: std.mem.Allocator,
    current: std.ArrayList(u8) = .empty,
    durable: std.ArrayList(u8) = .empty,
    /// Writes since the last successful sync, oldest first.
    unsynced: std.ArrayList(PendingWrite) = .empty,
    faults: Faults = .{},
    stats: Stats = .{},
    /// Source of `File.random`. Seeded with a constant, so a test that fails
    /// for one seed fails again.
    prng: std.Random.DefaultPrng = .init(prng_seed),

    const prng_seed: u64 = 0x5A17;

    /// Granularity at which a power loss can tear a write. 512 bytes is the
    /// smallest sector size disks report, so it is the worst case.
    pub const default_sector_size: usize = 512;

    const PendingWrite = struct {
        offset: u64,
        bytes: []u8,
    };

    /// Faults to inject. Counters count successful calls; when a counter
    /// reaches its limit, that call and every later one fails with
    /// `error.InputOutput` until the fault is cleared.
    pub const Faults = struct {
        fail_reads_after: ?u64 = null,
        fail_writes_after: ?u64 = null,
        fail_syncs_after: ?u64 = null,
    };

    pub const Stats = struct {
        reads: u64 = 0,
        writes: u64 = 0,
        syncs: u64 = 0,
    };

    /// What survives a simulated power loss.
    pub const CrashMode = union(enum) {
        /// Every unsynced write is lost.
        drop_unsynced,
        /// Every unsynced write survives (the OS flushed everything).
        keep_unsynced,
        /// Each sector of each unsynced write independently survives or not,
        /// chosen by the generator. Models torn and reordered writes.
        tear: struct { random: std.Random, sector_size: usize = default_sector_size },
    };

    pub fn init(allocator: std.mem.Allocator) MemFile {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemFile) void {
        self.clearUnsynced();
        self.unsynced.deinit(self.allocator);
        self.current.deinit(self.allocator);
        self.durable.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn file(self: *MemFile) File {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Simulates a power loss followed by a restart: afterwards, reads see
    /// only what survived according to `mode`. The surviving state becomes
    /// the new durable state.
    pub fn crash(self: *MemFile, mode: CrashMode) Error!void {
        self.current.clearRetainingCapacity();
        try self.current.appendSlice(self.allocator, self.durable.items);
        switch (mode) {
            .drop_unsynced => {},
            .keep_unsynced => for (self.unsynced.items) |write| {
                try self.applyWrite(write.bytes, write.offset);
            },
            .tear => |tear| for (self.unsynced.items) |write| {
                var start: usize = 0;
                while (start < write.bytes.len) : (start += tear.sector_size) {
                    const end = @min(start + tear.sector_size, write.bytes.len);
                    if (tear.random.boolean()) {
                        try self.applyWrite(write.bytes[start..end], write.offset + start);
                    }
                }
            },
        }
        self.clearUnsynced();
        try self.makeDurable();
    }

    const vtable: File.VTable = .{
        .readAt = readAt,
        .writeAt = writeAt,
        .sync = sync,
        .length = length,
        .setLength = setLength,
        .random = random,
    };

    fn fromPtr(ptr: *anyopaque) *MemFile {
        return @ptrCast(@alignCast(ptr));
    }

    fn checkFault(limit: ?u64, count: u64) Error!void {
        if (limit) |max| if (count >= max) return error.InputOutput;
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize {
        const self = fromPtr(ptr);
        try checkFault(self.faults.fail_reads_after, self.stats.reads);
        self.stats.reads += 1;
        const len = self.current.items.len;
        if (offset >= len) return 0;
        const start: usize = @intCast(offset);
        const count = @min(buffer.len, len - start);
        @memcpy(buffer[0..count], self.current.items[start..][0..count]);
        return count;
    }

    fn writeAt(ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void {
        const self = fromPtr(ptr);
        try checkFault(self.faults.fail_writes_after, self.stats.writes);
        self.stats.writes += 1;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        // Record the write only once it is applied: a failed write must not
        // leave its freed copy in the list.
        try self.unsynced.ensureUnusedCapacity(self.allocator, 1);
        try self.applyWrite(bytes, offset);
        self.unsynced.appendAssumeCapacity(.{ .offset = offset, .bytes = copy });
    }

    fn sync(ptr: *anyopaque) Error!void {
        const self = fromPtr(ptr);
        try checkFault(self.faults.fail_syncs_after, self.stats.syncs);
        self.stats.syncs += 1;
        try self.makeDurable();
        self.clearUnsynced();
    }

    fn length(ptr: *anyopaque) Error!u64 {
        return fromPtr(ptr).current.items.len;
    }

    fn setLength(ptr: *anyopaque, new_length: u64) Error!void {
        const self = fromPtr(ptr);
        try self.resize(new_length);
    }

    fn random(ptr: *anyopaque, buffer: []u8) void {
        fromPtr(ptr).prng.random().bytes(buffer);
    }

    fn resize(self: *MemFile, new_length: u64) Error!void {
        const new_len = std.math.cast(usize, new_length) orelse return error.FileTooBig;
        const old_len = self.current.items.len;
        try self.current.resize(self.allocator, new_len);
        if (new_len > old_len) @memset(self.current.items[old_len..], 0);
    }

    fn applyWrite(self: *MemFile, bytes: []const u8, offset: u64) Error!void {
        const end = std.math.add(u64, offset, bytes.len) catch return error.FileTooBig;
        if (end > self.current.items.len) try self.resize(end);
        const start: usize = @intCast(offset);
        @memcpy(self.current.items[start..][0..bytes.len], bytes);
    }

    fn makeDurable(self: *MemFile) Error!void {
        self.durable.clearRetainingCapacity();
        try self.durable.appendSlice(self.allocator, self.current.items);
    }

    fn clearUnsynced(self: *MemFile) void {
        for (self.unsynced.items) |write| self.allocator.free(write.bytes);
        self.unsynced.clearRetainingCapacity();
    }
};

const testing = std.testing;

test "MemFile reads back what was written and zero-fills gaps" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const f = mem.file();

    try f.writeAt("abc", 4);
    try testing.expectEqual(@as(u64, 7), try f.length());

    var buffer: [8]u8 = undefined;
    const read = try f.readAt(&buffer, 0);
    try testing.expectEqual(@as(usize, 7), read);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 'a', 'b', 'c' }, buffer[0..read]);
    try testing.expectEqual(@as(usize, 0), try f.readAt(&buffer, 100));
    try testing.expectError(error.ShortRead, f.readExactAt(&buffer, 0));
}

test "MemFile crash drops unsynced writes and keeps synced ones" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const f = mem.file();

    try f.writeAt("durable", 0);
    try f.sync();
    try f.writeAt("XXXXXXX", 0);
    try f.writeAt("tail", 7);
    try mem.crash(.drop_unsynced);

    var buffer: [16]u8 = undefined;
    const read = try f.readAt(&buffer, 0);
    try testing.expectEqualStrings("durable", buffer[0..read]);
}

test "MemFile crash can keep unsynced writes" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const f = mem.file();

    try f.writeAt("one", 0);
    try mem.crash(.keep_unsynced);
    var buffer: [3]u8 = undefined;
    try f.readExactAt(&buffer, 0);
    try testing.expectEqualStrings("one", &buffer);
}

test "MemFile torn crash keeps a per-sector subset of each write" {
    const sector_size = 4;
    const sectors = 64;
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const f = mem.file();

    const zeros: [sector_size * sectors]u8 = @splat(0);
    try f.writeAt(&zeros, 0);
    try f.sync();
    const ones: [sector_size * sectors]u8 = @splat(0xff);
    try f.writeAt(&ones, 0);

    var prng = std.Random.DefaultPrng.init(testing.random_seed);
    try mem.crash(.{ .tear = .{ .random = prng.random(), .sector_size = sector_size } });

    var buffer: [sector_size * sectors]u8 = undefined;
    try f.readExactAt(&buffer, 0);
    var kept: usize = 0;
    var index: usize = 0;
    while (index < sectors) : (index += 1) {
        const sector = buffer[index * sector_size ..][0..sector_size];
        // A sector is either entirely old or entirely new, never mixed.
        const all_new = std.mem.allEqual(u8, sector, 0xff);
        const all_old = std.mem.allEqual(u8, sector, 0);
        try testing.expect(all_new or all_old);
        if (all_new) kept += 1;
    }
    // With 64 fair coin flips, all-or-nothing is vanishingly unlikely.
    try testing.expect(kept > 0 and kept < sectors);
}

test "MemFile injects I/O faults" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const f = mem.file();

    mem.faults.fail_writes_after = 1;
    try f.writeAt("ok", 0);
    try testing.expectError(error.InputOutput, f.writeAt("no", 0));

    mem.faults.fail_syncs_after = 0;
    try testing.expectError(error.InputOutput, f.sync());

    mem.faults.fail_reads_after = 0;
    var buffer: [2]u8 = undefined;
    try testing.expectError(error.InputOutput, f.readAt(&buffer, 0));
}

test "MemFile write that runs out of memory keeps no freed bytes" {
    const allocations_in_first_write = 3;
    for (0..allocations_in_first_write + 1) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var mem = MemFile.init(failing.allocator());
        defer mem.deinit();
        const f = mem.file();
        f.writeAt("abc", 0) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), mem.unsynced.items.len);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), mem.unsynced.items.len);
    }
}

test "MemFile setLength truncates and zero-extends" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    const f = mem.file();

    try f.writeAt("abcdef", 0);
    try f.setLength(3);
    try f.setLength(5);
    var buffer: [5]u8 = undefined;
    try f.readExactAt(&buffer, 0);
    try testing.expectEqualSlices(u8, &.{ 'a', 'b', 'c', 0, 0 }, &buffer);
}

test "OsFile round-trips data and refuses a second opener" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const name = "test.zite";

    var first = try OsFile.open(io, tmp.dir, name, .{ .mode = .create_new });
    defer first.close();
    const f = first.file();
    try f.writeAt("hello", 0);
    try f.sync();
    try testing.expectEqual(@as(u64, 5), try f.length());

    var buffer: [5]u8 = undefined;
    try f.readExactAt(&buffer, 0);
    try testing.expectEqualStrings("hello", &buffer);

    try testing.expectError(error.PathAlreadyExists, OsFile.open(io, tmp.dir, name, .{ .mode = .create_new }));
    try testing.expectError(error.DatabaseLocked, OsFile.open(io, tmp.dir, name, .{ .mode = .open_existing }));
    try testing.expectError(error.FileNotFound, OsFile.open(io, tmp.dir, "missing.zite", .{ .mode = .open_existing }));

    // open_or_create without a lock: creates once, then reopens the same file.
    const side = "test.zite-wal";
    var created = try OsFile.open(io, tmp.dir, side, .{ .mode = .open_or_create, .lock = false });
    try created.file().writeAt("w", 0);
    created.close();
    var reopened = try OsFile.open(io, tmp.dir, side, .{ .mode = .open_or_create, .lock = false });
    defer reopened.close();
    try testing.expectEqual(@as(u64, 1), try reopened.file().length());
}
