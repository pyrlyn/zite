//! Write-ahead log.
//!
//! Every page change reaches the main database file through the WAL. A
//! transaction appends one frame per changed page; its last frame is a
//! *commit frame*. A transaction is visible once its commit frame is in the
//! log, and durable once the log is synced. Checkpointing copies the latest
//! committed version of each page into the main file and then resets the
//! log.
//!
//! File layout (all integers little-endian):
//!
//! WAL header, `WalHeader.size` bytes:
//!
//! | Offset | Size | Field                                   |
//! |--------|------|-----------------------------------------|
//! | 0      | 8    | magic `"ZiteWAL\x01"`                   |
//! | 8      | 4    | WAL format version                      |
//! | 12     | 4    | page size                               |
//! | 16     | 8    | salt: random, changed on every reset    |
//! | 24     | 4    | reserved, 0                             |
//! | 28     | 4    | CRC-32C of bytes [0, 28)                |
//!
//! Then frames, each `FrameHeader.size` bytes followed by one page:
//!
//! | Offset | Size | Field                                              |
//! |--------|------|----------------------------------------------------|
//! | 0      | 4    | page number                                        |
//! | 4      | 4    | page count after commit; 0 if not a commit frame   |
//! | 8      | 8    | salt (must equal the WAL header's)                 |
//! | 16     | 4    | reserved, 0                                        |
//! | 20     | 4    | chained checksum                                   |
//!
//! The chained checksum of frame `i` is CRC-32C over the previous frame's
//! checksum (the header checksum for frame 0), the first 20 bytes of the
//! frame header and the page. Recovery walks frames from the start and stops
//! at the first frame whose salt or checksum does not match: a torn frame, a
//! frame left over from before the last reset, or the end of the file. It
//! keeps every transaction up to the last valid commit frame.

const std = @import("std");
const format = @import("format.zig");
const vfs = @import("../os/vfs.zig");

const PageNumber = format.PageNumber;
const Crc = format.Crc;

/// Index of a frame in the log, counted from 0.
pub const FrameNumber = u32;

/// Frames the log buffers before writing them out with one call.
pub const write_buffer_frames: u32 = 64;

/// Conventional file name suffix: the WAL of `app.zite` is `app.zite-wal`.
pub const file_suffix = "-wal";

pub const magic = "ZiteWAL\x01";
pub const format_version: u32 = 1;

pub const Error = vfs.Error || error{
    /// The log is full (more frames than `FrameNumber` can count).
    WalFull,
};

pub const WalHeader = struct {
    page_size: u32,
    salt: u64,
    /// CRC-32C of the encoded header; seeds the frame checksum chain.
    checksum: u32 = 0,

    pub const size = 32;

    const magic_offset = 0;
    const version_offset = 8;
    const page_size_offset = 12;
    const salt_offset = 16;
    const reserved_offset = 24;
    const checksum_offset = 28;
    const reserved_len = 4;

    /// Encodes the header and fills in `checksum`.
    pub fn encode(self: *WalHeader, out: *[size]u8) void {
        @memcpy(out[magic_offset..][0..magic.len], magic);
        std.mem.writeInt(u32, out[version_offset..][0..4], format_version, .little);
        std.mem.writeInt(u32, out[page_size_offset..][0..4], self.page_size, .little);
        std.mem.writeInt(u64, out[salt_offset..][0..8], self.salt, .little);
        @memset(out[reserved_offset..][0..reserved_len], 0);
        self.checksum = Crc.hash(out[0..checksum_offset]);
        std.mem.writeInt(u32, out[checksum_offset..][0..4], self.checksum, .little);
    }

    /// Returns null if the bytes are not a valid WAL header.
    pub fn decode(bytes: *const [size]u8) ?WalHeader {
        if (!std.mem.eql(u8, bytes[magic_offset..][0..magic.len], magic)) return null;
        const checksum = std.mem.readInt(u32, bytes[checksum_offset..][0..4], .little);
        if (checksum != Crc.hash(bytes[0..checksum_offset])) return null;
        if (std.mem.readInt(u32, bytes[version_offset..][0..4], .little) != format_version) return null;
        const page_size = std.mem.readInt(u32, bytes[page_size_offset..][0..4], .little);
        if (!format.isValidPageSize(page_size)) return null;
        return .{
            .page_size = page_size,
            .salt = std.mem.readInt(u64, bytes[salt_offset..][0..8], .little),
            .checksum = checksum,
        };
    }
};

pub const FrameHeader = struct {
    page_number: PageNumber,
    /// Page count of the database after this commit; 0 if not a commit frame.
    commit_page_count: PageNumber,
    salt: u64,
    checksum: u32 = 0,

    pub const size = 24;

    const page_number_offset = 0;
    const commit_offset = 4;
    const salt_offset = 8;
    const reserved_offset = 16;
    const checksum_offset = 20;
    const reserved_len = 4;

    pub fn isCommit(self: FrameHeader) bool {
        return self.commit_page_count != 0;
    }

    fn encodeFields(self: FrameHeader, out: *[size]u8) void {
        std.mem.writeInt(PageNumber, out[page_number_offset..][0..4], self.page_number, .little);
        std.mem.writeInt(PageNumber, out[commit_offset..][0..4], self.commit_page_count, .little);
        std.mem.writeInt(u64, out[salt_offset..][0..8], self.salt, .little);
        @memset(out[reserved_offset..][0..reserved_len], 0);
    }

    fn decodeFields(bytes: *const [size]u8) FrameHeader {
        return .{
            .page_number = std.mem.readInt(PageNumber, bytes[page_number_offset..][0..4], .little),
            .commit_page_count = std.mem.readInt(PageNumber, bytes[commit_offset..][0..4], .little),
            .salt = std.mem.readInt(u64, bytes[salt_offset..][0..8], .little),
            .checksum = std.mem.readInt(u32, bytes[checksum_offset..][0..4], .little),
        };
    }
};

/// Computes the chained checksum of a frame.
fn chainChecksum(previous: u32, header_bytes: *const [FrameHeader.size]u8, page: []const u8) u32 {
    var previous_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &previous_bytes, previous, .little);
    var crc = Crc.init();
    crc.update(&previous_bytes);
    crc.update(header_bytes[0..FrameHeader.checksum_offset]);
    crc.update(page);
    return crc.final();
}

pub const Wal = struct {
    allocator: std.mem.Allocator,
    file: vfs.File,
    header: WalHeader,
    /// Committed frames per page, ascending. Only frames below
    /// `committed_frames` appear here.
    index: std.AutoHashMapUnmanaged(PageNumber, std.ArrayList(FrameNumber)) = .empty,
    /// Latest frame per page written by the open transaction.
    pending: std.AutoHashMapUnmanaged(PageNumber, FrameNumber) = .empty,
    /// Frames [0, committed_frames) belong to committed transactions.
    committed_frames: FrameNumber = 0,
    /// Frames written, committed or not. New frames go here.
    frame_count: FrameNumber = 0,
    /// Chain value after the last committed frame.
    committed_chain: u32,
    /// Chain value after the last written frame.
    chain: u32,
    /// Page count recorded by the last commit frame, or null if the log
    /// holds no commit.
    committed_page_count: ?PageNumber = null,
    frame_header_buffer: [FrameHeader.size]u8 = undefined,
    /// Frames of the open transaction not yet written to the file, so a
    /// transaction goes out in large writes. Flushed by every commit, by
    /// sync, and when full; readFrame serves frames still in it.
    frame_buffer: ?[]u8 = null,
    /// Frame number of the first buffered frame.
    buffered_first: FrameNumber = 0,
    /// Frames in frame_buffer.
    buffered: u32 = 0,
    /// The header in the file may not be `header`: writing it failed
    /// part-way. The next append writes it again before any frame.
    header_stale: bool = false,

    /// A random salt for a log whose previous salt is unknown, so no frame
    /// an older log left behind can match the new header.
    pub fn randomSalt(file: vfs.File) u64 {
        var bytes: [@sizeOf(u64)]u8 = undefined;
        file.random(&bytes);
        return std.mem.readInt(u64, &bytes, .little);
    }

    /// Truncates `file` and starts an empty log with `salt`. Syncs unless
    /// `sync` is false.
    pub fn create(allocator: std.mem.Allocator, file: vfs.File, page_size: u32, salt: u64, sync_file: bool) Error!Wal {
        var self: Wal = .{
            .allocator = allocator,
            .file = file,
            .header = .{ .page_size = page_size, .salt = salt },
            .committed_chain = 0,
            .chain = 0,
        };
        try self.writeFreshHeader(sync_file);
        return self;
    }

    /// Opens the log in `file` and recovers every committed transaction.
    /// A missing, damaged or foreign header (wrong page size) means the
    /// main file is authoritative: the log is reset to empty, with a salt
    /// that its old frames do not carry.
    pub fn open(allocator: std.mem.Allocator, file: vfs.File, page_size: u32, sync_file: bool) (Error || error{ShortRead})!Wal {
        var header_bytes: [WalHeader.size]u8 = undefined;
        const read = try file.readAt(&header_bytes, 0);
        const decoded = if (read == header_bytes.len) WalHeader.decode(&header_bytes) else null;
        const header = decoded orelse return create(allocator, file, page_size, randomSalt(file), sync_file);
        if (header.page_size != page_size) return create(allocator, file, page_size, header.salt +% 1, sync_file);

        var self: Wal = .{
            .allocator = allocator,
            .file = file,
            .header = header,
            .committed_chain = header.checksum,
            .chain = header.checksum,
        };
        errdefer self.deinit();
        try self.recover();
        return self;
    }

    /// Writes the buffered frames with one call. On error they stay buffered.
    fn flush(self: *Wal) Error!void {
        if (self.buffered == 0) return;
        const frame_size: usize = @intCast(self.frameSize());
        try self.file.writeAt(self.frame_buffer.?[0 .. @as(usize, self.buffered) * frame_size], self.frameOffset(self.buffered_first));
        self.buffered = 0;
    }

    fn frameBuffer(self: *Wal) Error![]u8 {
        if (self.frame_buffer) |buffer| return buffer;
        const buffer = try self.allocator.alloc(u8, @as(usize, @intCast(self.frameSize())) * write_buffer_frames);
        self.frame_buffer = buffer;
        return buffer;
    }

    pub fn deinit(self: *Wal) void {
        if (self.frame_buffer) |buffer| self.allocator.free(buffer);
        self.clearIndex();
        self.index.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn frameSize(self: *const Wal) u64 {
        return FrameHeader.size + @as(u64, self.header.page_size);
    }

    fn frameOffset(self: *const Wal, frame: FrameNumber) u64 {
        return WalHeader.size + @as(u64, frame) * self.frameSize();
    }

    /// True if a transaction has written frames that are not committed.
    pub fn hasPending(self: *const Wal) bool {
        return self.frame_count != self.committed_frames;
    }

    /// Latest committed frame for `page` among the first `snapshot` frames.
    /// A reader that started when `committed_frames` was `snapshot` sees
    /// exactly these versions, whatever commits happen later.
    pub fn findCommitted(self: *const Wal, page: PageNumber, snapshot: FrameNumber) ?FrameNumber {
        const frames = self.index.get(page) orelse return null;
        // Frames are ascending: binary search for the last one below snapshot.
        const below = std.sort.lowerBound(FrameNumber, frames.items, snapshot, orderFrame);
        if (below == 0) return null;
        return frames.items[below - 1];
    }

    fn orderFrame(context: FrameNumber, item: FrameNumber) std.math.Order {
        return std.math.order(context, item);
    }

    /// Latest version of `page` visible to the writer: its own pending
    /// frame first, then the latest committed one.
    pub fn findLatest(self: *const Wal, page: PageNumber) ?FrameNumber {
        if (self.pending.get(page)) |frame| return frame;
        return self.findCommitted(page, self.committed_frames);
    }

    /// Reads the page stored in `frame` into `page`.
    pub fn readFrame(self: *Wal, frame: FrameNumber, page: []u8) (Error || error{ShortRead})!void {
        std.debug.assert(page.len == self.header.page_size);
        if (self.buffered != 0 and frame >= self.buffered_first and frame - self.buffered_first < self.buffered) {
            const frame_size: usize = @intCast(self.frameSize());
            const slot = self.frame_buffer.?[@as(usize, frame - self.buffered_first) * frame_size ..][0..frame_size];
            @memcpy(page, slot[FrameHeader.size..]);
            return;
        }
        try self.file.readExactAt(page, self.frameOffset(frame) + FrameHeader.size);
    }

    /// Appends a frame holding `page`. A non-zero `commit_page_count` makes
    /// it a commit frame: the open transaction becomes committed (visible;
    /// durable after `sync`). On error nothing is recorded as written.
    pub fn append(self: *Wal, page_number: PageNumber, page: []const u8, commit_page_count: PageNumber) Error!void {
        std.debug.assert(page.len == self.header.page_size);
        if (self.frame_count == std.math.maxInt(FrameNumber)) return error.WalFull;
        // Frames chained to a header that is not in the file would be
        // dropped by recovery. Whoever syncs the frames syncs the header.
        if (self.header_stale) try self.writeFreshHeader(false);
        const frame = self.frame_count;
        var header: FrameHeader = .{
            .page_number = page_number,
            .commit_page_count = commit_page_count,
            .salt = self.header.salt,
        };
        header.encodeFields(&self.frame_header_buffer);
        header.checksum = chainChecksum(self.chain, &self.frame_header_buffer, page);
        std.mem.writeInt(u32, self.frame_header_buffer[FrameHeader.checksum_offset..][0..4], header.checksum, .little);

        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const buffer = try self.frameBuffer();
        if (self.buffered == write_buffer_frames) try self.flush();
        // Recovery replays a commit frame once it is in the file, so make
        // room in the index before writing it: the merge after the write
        // must not fail and leave a commit on disk that memory dropped.
        if (header.isCommit()) try self.reserveIndex(page_number);
        if (self.buffered == 0) self.buffered_first = frame;
        const frame_size: usize = @intCast(self.frameSize());
        const slot = buffer[@as(usize, self.buffered) * frame_size ..][0..frame_size];
        @memcpy(slot[0..FrameHeader.size], &self.frame_header_buffer);
        @memcpy(slot[FrameHeader.size..], page);
        self.buffered += 1;
        if (header.isCommit()) {
            self.flush() catch |err| {
                self.buffered -= 1;
                self.dropEmptySlots(page_number);
                return err;
            };
        }

        self.pending.putAssumeCapacity(page_number, frame);
        self.frame_count = frame + 1;
        self.chain = header.checksum;
        if (header.isCommit()) self.mergePending(commit_page_count);
    }

    /// Forgets every frame of the open transaction. The next frame
    /// overwrites the first of them.
    pub fn rollback(self: *Wal) void {
        // Commits flush, so every buffered frame belongs to this transaction.
        self.buffered = 0;
        self.pending.clearRetainingCapacity();
        self.frame_count = self.committed_frames;
        self.chain = self.committed_chain;
    }

    pub fn sync(self: *Wal) Error!void {
        try self.flush();
        try self.file.sync();
    }

    pub const LatestEntry = struct { page: PageNumber, frame: FrameNumber };

    /// Iterates pages with their latest committed frame. Used by checkpoint.
    pub const LatestIterator = struct {
        inner: std.AutoHashMapUnmanaged(PageNumber, std.ArrayList(FrameNumber)).Iterator,

        pub fn next(self: *LatestIterator) ?LatestEntry {
            const entry = self.inner.next() orelse return null;
            const frames = entry.value_ptr.items;
            return .{ .page = entry.key_ptr.*, .frame = frames[frames.len - 1] };
        }
    };

    pub fn latestCommitted(self: *const Wal) LatestIterator {
        return .{ .inner = self.index.iterator() };
    }

    /// Empties the log after a checkpoint: truncates the file and writes a
    /// header with a new salt, so any frame that survives on disk is
    /// rejected by recovery. Requires no open transaction.
    pub fn reset(self: *Wal, sync_file: bool) Error!void {
        std.debug.assert(!self.hasPending());
        self.clearIndex();
        self.committed_frames = 0;
        self.frame_count = 0;
        self.committed_page_count = null;
        self.header.salt +%= 1;
        try self.writeFreshHeader(sync_file);
    }

    fn writeFreshHeader(self: *Wal, sync_file: bool) Error!void {
        // Truncate first: a crash before the new header lands leaves an
        // empty log, which recovery treats as "main file is authoritative".
        self.header_stale = true;
        try self.file.setLength(0);
        var bytes: [WalHeader.size]u8 = undefined;
        self.header.encode(&bytes);
        try self.file.writeAt(&bytes, 0);
        if (sync_file) try self.file.sync();
        self.chain = self.header.checksum;
        self.committed_chain = self.header.checksum;
        self.header_stale = false;
    }

    fn commitPending(self: *Wal, page_count: PageNumber) Error!void {
        try self.reserveIndex(null);
        self.mergePending(page_count);
    }

    /// Makes room in the index for one more frame of every page in the open
    /// transaction, and of `extra` if given, so `mergePending` cannot fail.
    /// On error, removes the entries it added.
    fn reserveIndex(self: *Wal, extra: ?PageNumber) Error!void {
        errdefer self.dropEmptySlots(extra);
        var it = self.pending.iterator();
        while (it.next()) |entry| try self.reserveSlot(entry.key_ptr.*);
        if (extra) |page| try self.reserveSlot(page);
    }

    fn reserveSlot(self: *Wal, page: PageNumber) Error!void {
        const slot = try self.index.getOrPut(self.allocator, page);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.ensureUnusedCapacity(self.allocator, 1);
    }

    /// Removes the index entries that `reserveIndex` added and no commit
    /// filled: LatestIterator must never see an empty frame list.
    fn dropEmptySlots(self: *Wal, extra: ?PageNumber) void {
        var it = self.pending.iterator();
        while (it.next()) |entry| self.dropEmptySlot(entry.key_ptr.*);
        if (extra) |page| self.dropEmptySlot(page);
    }

    fn dropEmptySlot(self: *Wal, page: PageNumber) void {
        const frames = self.index.getPtr(page) orelse return;
        if (frames.items.len != 0) return;
        frames.deinit(self.allocator);
        _ = self.index.remove(page);
    }

    /// Moves the open transaction's frames into the index and makes them
    /// committed. `reserveIndex` must have made room for every one.
    fn mergePending(self: *Wal, page_count: PageNumber) void {
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            self.index.getPtr(entry.key_ptr.*).?.appendAssumeCapacity(entry.value_ptr.*);
        }
        self.pending.clearRetainingCapacity();
        self.committed_frames = self.frame_count;
        self.committed_chain = self.chain;
        self.committed_page_count = page_count;
    }

    fn recover(self: *Wal) (Error || error{ShortRead})!void {
        const length = try self.file.length();
        const page = try self.allocator.alloc(u8, self.header.page_size);
        defer self.allocator.free(page);

        var frame: FrameNumber = 0;
        while (frame < std.math.maxInt(FrameNumber)) : (frame += 1) {
            const offset = self.frameOffset(frame);
            if (offset + self.frameSize() > length) break;
            try self.file.readExactAt(&self.frame_header_buffer, offset);
            try self.file.readExactAt(page, offset + FrameHeader.size);
            const header = FrameHeader.decodeFields(&self.frame_header_buffer);
            if (header.salt != self.header.salt) break;
            if (header.checksum != chainChecksum(self.chain, &self.frame_header_buffer, page)) break;

            try self.pending.put(self.allocator, header.page_number, frame);
            self.frame_count = frame + 1;
            self.chain = header.checksum;
            if (header.isCommit()) try self.commitPending(header.commit_page_count);
        }
        // Frames after the last commit belong to a transaction that never
        // committed: drop them.
        self.rollback();
    }

    fn clearIndex(self: *Wal) void {
        var it = self.index.valueIterator();
        while (it.next()) |frames| frames.deinit(self.allocator);
        self.index.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
    }
};

const testing = std.testing;
const MemFile = vfs.MemFile;
const test_page_size = format.min_page_size;

fn testPage(buffer: []u8, page_number: PageNumber, value: u8) void {
    format.initPage(buffer, format.PageType.first_engine_type, page_number);
    @memset(format.payload(buffer), value);
    format.seal(buffer);
}

fn expectFrameValue(wal: *Wal, frame: FrameNumber, value: u8) !void {
    var buffer: [test_page_size]u8 = undefined;
    try wal.readFrame(frame, &buffer);
    try testing.expectEqual(value, format.payload(&buffer)[0]);
}

test "WAL header round-trips and rejects damage" {
    var header: WalHeader = .{ .page_size = test_page_size, .salt = 0x1234 };
    var bytes: [WalHeader.size]u8 = undefined;
    header.encode(&bytes);
    const decoded = WalHeader.decode(&bytes).?;
    try testing.expectEqual(header.page_size, decoded.page_size);
    try testing.expectEqual(header.salt, decoded.salt);
    try testing.expectEqual(header.checksum, decoded.checksum);

    var damaged = bytes;
    damaged[WalHeader.salt_offset] ^= 1;
    try testing.expect(WalHeader.decode(&damaged) == null);
    damaged = bytes;
    damaged[0] ^= 1;
    try testing.expect(WalHeader.decode(&damaged) == null);
}

test "committed frames are visible, pending frames only to the writer" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
    defer wal.deinit();
    var page: [test_page_size]u8 = undefined;

    testPage(&page, 1, 'a');
    try wal.append(1, &page, 0);
    try testing.expect(wal.hasPending());
    try testing.expectEqual(@as(?FrameNumber, null), wal.findCommitted(1, wal.committed_frames));
    try testing.expectEqual(@as(?FrameNumber, 0), wal.findLatest(1));

    testPage(&page, 0, 'h');
    try wal.append(0, &page, 2);
    try testing.expect(!wal.hasPending());
    try testing.expectEqual(@as(?FrameNumber, 0), wal.findCommitted(1, wal.committed_frames));
    try testing.expectEqual(@as(?PageNumber, 2), wal.committed_page_count);
    try expectFrameValue(&wal, 0, 'a');
}

test "snapshots see the versions committed before they started" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
    defer wal.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 2;

    testPage(&page, 1, 'a');
    try wal.append(1, &page, page_count);
    const snapshot_a = wal.committed_frames;
    testPage(&page, 1, 'b');
    try wal.append(1, &page, page_count);
    const snapshot_b = wal.committed_frames;

    try expectFrameValue(&wal, wal.findCommitted(1, snapshot_a).?, 'a');
    try expectFrameValue(&wal, wal.findCommitted(1, snapshot_b).?, 'b');
    try testing.expectEqual(@as(?FrameNumber, null), wal.findCommitted(1, 0));
}

test "rollback forgets pending frames and the next frame overwrites them" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
    defer wal.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 3;

    testPage(&page, 1, 'a');
    try wal.append(1, &page, page_count);
    testPage(&page, 2, 'x');
    try wal.append(2, &page, 0);
    wal.rollback();
    try testing.expectEqual(@as(?FrameNumber, null), wal.findLatest(2));
    try testing.expectEqual(wal.committed_frames, wal.frame_count);

    testPage(&page, 2, 'y');
    try wal.append(2, &page, page_count);
    try testing.expectEqual(@as(?FrameNumber, 1), wal.findLatest(2));
    try expectFrameValue(&wal, 1, 'y');
}

test "recovery keeps committed transactions and drops the uncommitted tail" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 3;
    {
        var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
        defer wal.deinit();
        testPage(&page, 1, 'a');
        try wal.append(1, &page, page_count);
        testPage(&page, 2, 'b');
        try wal.append(2, &page, 0); // never committed
        try wal.sync();
    }
    var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
    defer wal.deinit();
    try testing.expectEqual(@as(FrameNumber, 1), wal.committed_frames);
    try testing.expect(!wal.hasPending());
    try testing.expectEqual(@as(?FrameNumber, null), wal.findLatest(2));
    try expectFrameValue(&wal, wal.findLatest(1).?, 'a');
}

test "recovery stops at a torn frame" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 3;
    var second_frame_offset: u64 = undefined;
    {
        var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
        defer wal.deinit();
        testPage(&page, 1, 'a');
        try wal.append(1, &page, page_count);
        second_frame_offset = wal.frameOffset(wal.frame_count);
        testPage(&page, 2, 'b');
        try wal.append(2, &page, page_count);
        try wal.sync();
    }
    // Damage the last byte of the second frame's page.
    const last_byte = second_frame_offset + FrameHeader.size + test_page_size - 1;
    var byte: [1]u8 = undefined;
    try mem.file().readExactAt(&byte, last_byte);
    try mem.file().writeAt(&.{byte[0] ^ 1}, last_byte);

    var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
    defer wal.deinit();
    try testing.expectEqual(@as(FrameNumber, 1), wal.committed_frames);
    try testing.expectEqual(@as(?FrameNumber, null), wal.findLatest(2));
}

test "reset rejects frames left over from before it" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 2;
    var old_frame: [FrameHeader.size + test_page_size]u8 = undefined;
    {
        var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
        defer wal.deinit();
        testPage(&page, 1, 'a');
        try wal.append(1, &page, page_count);
        try mem.file().readExactAt(&old_frame, WalHeader.size);
        try wal.reset(true);
    }
    // Simulate a file system that resurrected the old frame after the
    // truncation: the new salt still rejects it.
    try mem.file().writeAt(&old_frame, WalHeader.size);
    var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
    defer wal.deinit();
    try testing.expectEqual(@as(FrameNumber, 0), wal.committed_frames);
}

test "a reset that fails part-way leaves a log that keeps later commits" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 2;
    // The fresh header is written but its sync fails; then its write fails.
    for ([_]MemFile.Faults{ .{ .fail_syncs_after = 0 }, .{ .fail_writes_after = 0 } }) |faults| {
        {
            var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
            defer wal.deinit();
            testPage(&page, 1, 'a');
            try wal.append(1, &page, page_count);
            mem.stats = .{};
            mem.faults = faults;
            try testing.expectError(error.InputOutput, wal.reset(true));
            mem.faults = .{};
            testPage(&page, 1, 'b');
            try wal.append(1, &page, page_count);
            try wal.sync();
        }
        var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
        defer wal.deinit();
        try testing.expectEqual(@as(FrameNumber, 1), wal.committed_frames);
        try expectFrameValue(&wal, wal.findLatest(1).?, 'b');
    }
}

test "a damaged or foreign header resets the log" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var page: [test_page_size]u8 = undefined;
    {
        var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
        defer wal.deinit();
        testPage(&page, 1, 'a');
        try wal.append(1, &page, 2);
    }
    {
        // Opened by a database with another page size: not our log.
        var wal = try Wal.open(testing.allocator, mem.file(), test_page_size * 2, true);
        defer wal.deinit();
        try testing.expectEqual(@as(FrameNumber, 0), wal.committed_frames);
        try testing.expectEqual(@as(u64, WalHeader.size), try mem.file().length());
    }
    try mem.file().writeAt("garbage", 0);
    var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
    defer wal.deinit();
    try testing.expectEqual(@as(FrameNumber, 0), wal.committed_frames);
}

test "a log reset after a damaged header rejects the frames it held" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var page: [test_page_size]u8 = undefined;
    const page_count = 2;
    const old_salts = [_]u64{ 0, 1, std.math.maxInt(u64) };
    var old_frame: [FrameHeader.size + test_page_size]u8 = undefined;
    for (old_salts) |old_salt| {
        {
            var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, old_salt, true);
            defer wal.deinit();
            testPage(&page, 1, 'a');
            try wal.append(1, &page, page_count);
        }
        try mem.file().readExactAt(&old_frame, WalHeader.size);
        try mem.file().writeAt("garbage", 0);
        {
            var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
            defer wal.deinit();
            try testing.expect(wal.header.salt != old_salt);
        }
        // Simulate a file system that resurrected the old frame after the
        // truncation: the new salt rejects it.
        try mem.file().writeAt(&old_frame, WalHeader.size);
        var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
        defer wal.deinit();
        try testing.expectEqual(@as(FrameNumber, 0), wal.committed_frames);
    }
}

test "a log file on disk gets a new salt on every reset after damage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try vfs.OsFile.open(testing.io, tmp.dir, "log" ++ file_suffix, .{ .mode = .create_new });
    defer file.close();
    var salts: [3]u64 = undefined;
    for (&salts, 0..) |*salt, i| {
        try file.file().writeAt("garbage", 0);
        var wal = try Wal.open(testing.allocator, file.file(), test_page_size, false);
        defer wal.deinit();
        salt.* = wal.header.salt;
        for (salts[0..i]) |earlier| try testing.expect(salt.* != earlier);
    }
}

fn fuzzRecovery(_: void, smith: *testing.Smith) anyerror!void {
    _ = try recoverDamagedLog(smith);
}

/// Returns the number of frames that recovery kept.
fn recoverDamagedLog(smith: *testing.Smith) !FrameNumber {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    // A valid header followed by arbitrary bytes: recovery must not crash
    // and must only report frames that pass the checksum chain.
    {
        var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, smith.value(u64), true);
        defer wal.deinit();
        var page: [test_page_size]u8 = undefined;
        const max_frames = 4;
        const max_page = 8;
        const commit_page_count = max_page + 1;
        const frames = smith.valueRangeAtMost(u8, 0, max_frames);
        var i: u8 = 0;
        while (i < frames) : (i += 1) {
            const page_number = smith.valueRangeAtMost(PageNumber, 1, max_page);
            testPage(&page, page_number, smith.value(u8));
            try wal.append(page_number, &page, if (smith.value(bool)) commit_page_count else 0);
        }
        // Appended frames wait in a buffer until the log is synced.
        try wal.sync();
    }
    var noise: [FrameHeader.size + test_page_size]u8 = undefined;
    const noise_len = smith.slice(&noise);
    const noise_offset = smith.valueRangeAtMost(u64, 0, try mem.file().length());
    try mem.file().writeAt(noise[0..noise_len], noise_offset);

    var wal = try Wal.open(testing.allocator, mem.file(), test_page_size, false);
    defer wal.deinit();
    try testing.expect(!wal.hasPending());
    try testing.expect(wal.committed_frames <= wal.frame_count);
    return wal.committed_frames;
}

/// Logs with four frames: a commit of two, a commit of one, and one frame
/// that was never committed. From scripts/make_fuzz_corpus.py.
const recovery_corpus = [_][]const u8{
    @embedFile("fuzz_corpus/wal-uncommitted-tail.bin"),
    @embedFile("fuzz_corpus/wal-bytes-after-end.bin"),
    @embedFile("fuzz_corpus/wal-torn-second-commit.bin"),
    @embedFile("fuzz_corpus/wal-torn-first-frame.bin"),
    @embedFile("fuzz_corpus/wal-damaged-header.bin"),
};

test "the fuzz corpus of the log stops recovery at each kind of damage" {
    const kept = [recovery_corpus.len]FrameNumber{ 3, 3, 2, 0, 0 };
    for (recovery_corpus, kept) |input, expected| {
        var smith: testing.Smith = .{ .in = input };
        try testing.expectEqual(expected, try recoverDamagedLog(&smith));
    }
}

test "fuzz: WAL recovery never crashes on damaged logs" {
    try testing.fuzz({}, fuzzRecovery, .{ .corpus = &recovery_corpus });
}

test "frames beyond the write buffer read back before and after a flush" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var wal = try Wal.create(testing.allocator, mem.file(), test_page_size, 0, true);
    defer wal.deinit();
    var page: [test_page_size]u8 = undefined;
    const extra_frames = 3;
    const total: u32 = write_buffer_frames * 2 + extra_frames;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        testPage(&page, i + 1, @truncate(i));
        try wal.append(i + 1, &page, 0);
    }
    i = 0;
    while (i < total) : (i += 1) try expectFrameValue(&wal, i, @truncate(i));
    wal.rollback();
    try testing.expect(!wal.hasPending());

    const committed_value = 0xaa;
    testPage(&page, 1, committed_value);
    try wal.append(1, &page, 1);
    try wal.sync();
    var reopened = try Wal.open(testing.allocator, mem.file(), test_page_size, true);
    defer reopened.deinit();
    try testing.expectEqual(@as(FrameNumber, 1), reopened.committed_frames);
    try expectFrameValue(&reopened, 0, committed_value);
}

test "commitPending OOM does not leave empty frame lists in the index" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var wal = try Wal.create(failing.allocator(), mem.file(), test_page_size, 0, false);
    defer wal.deinit();

    var page: [test_page_size]u8 = undefined;
    testPage(&page, 1, 'a');
    try wal.append(1, &page, 0);
    testPage(&page, 2, 'b');
    try wal.append(2, &page, 0);

    failing.fail_index = failing.alloc_index + 2;
    testPage(&page, 0, 'h');
    try testing.expectError(error.OutOfMemory, wal.append(0, &page, 3));

    var it = wal.latestCommitted();
    while (it.next()) |_| {}
}

test "a commit that runs out of memory leaves no commit frame in the log" {
    var mem = MemFile.init(testing.allocator);
    defer mem.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    {
        var wal = try Wal.create(failing.allocator(), mem.file(), test_page_size, 0, false);
        defer wal.deinit();

        var page: [test_page_size]u8 = undefined;
        testPage(&page, 1, 'a');
        try wal.append(1, &page, 0);
        testPage(&page, 2, 'b');
        try wal.append(2, &page, 0);

        // The index runs out of memory while taking the commit: the caller
        // rolls back, so the commit frame must not reach the file.
        failing.fail_index = failing.alloc_index + 2;
        testPage(&page, 0, 'h');
        try testing.expectError(error.OutOfMemory, wal.append(0, &page, 3));
        wal.rollback();
        try testing.expectEqual(@as(FrameNumber, 0), wal.committed_frames);
    }
    var reopened = try Wal.open(testing.allocator, mem.file(), test_page_size, false);
    defer reopened.deinit();
    try testing.expectEqual(@as(FrameNumber, 0), reopened.committed_frames);
    try testing.expectEqual(null, reopened.findLatest(1));
}
