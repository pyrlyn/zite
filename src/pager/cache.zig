//! Fixed-capacity page cache with pin counts and clock eviction.
//!
//! The cache owns one contiguous buffer of `capacity * page_size` bytes,
//! split into frames. A frame holds one page and tracks whether it is
//! pinned (in use by a caller, never evicted), dirty (must be written
//! before reuse) and recently referenced (gets a second chance from the
//! clock hand).
//!
//! The cache does no I/O. The pager asks it for a victim frame, writes the
//! victim back if it is dirty, and then installs the new page in it.

const std = @import("std");
const format = @import("format.zig");

const PageNumber = format.PageNumber;

pub const FrameIndex = u32;

/// The pager pins at most a few pages per operation; a cache smaller than
/// this cannot make progress.
pub const min_capacity: u32 = 8;

pub const Frame = struct {
    page_number: PageNumber = format.null_page,
    pin_count: u32 = 0,
    in_use: bool = false,
    dirty: bool = false,
    referenced: bool = false,
};

pub const PageCache = struct {
    allocator: std.mem.Allocator,
    page_size: u32,
    frames: []Frame,
    buffer: []u8,
    map: std.AutoHashMapUnmanaged(PageNumber, FrameIndex) = .empty,
    clock_hand: FrameIndex = 0,
    /// Map removals since the last rehash. Removals leave tombstones that
    /// lengthen every probe; without a rehash an eviction-heavy workload
    /// degrades lookups towards a scan of the whole table.
    removals: u32 = 0,

    pub const Error = error{
        /// Every frame is pinned; release pages or enlarge the cache.
        CacheFull,
    } || std.mem.Allocator.Error;

    pub fn init(allocator: std.mem.Allocator, page_size: u32, frame_count: u32) std.mem.Allocator.Error!PageCache {
        std.debug.assert(frame_count >= min_capacity);
        const frames = try allocator.alloc(Frame, frame_count);
        errdefer allocator.free(frames);
        @memset(frames, .{});
        const buffer = try allocator.alloc(u8, @as(usize, frame_count) * page_size);
        errdefer allocator.free(buffer);
        var cache: PageCache = .{
            .allocator = allocator,
            .page_size = page_size,
            .frames = frames,
            .buffer = buffer,
        };
        try cache.map.ensureTotalCapacity(allocator, frame_count);
        return cache;
    }

    pub fn deinit(self: *PageCache) void {
        self.map.deinit(self.allocator);
        self.allocator.free(self.buffer);
        self.allocator.free(self.frames);
        self.* = undefined;
    }

    pub fn capacity(self: *const PageCache) u32 {
        return @intCast(self.frames.len);
    }

    pub fn data(self: *PageCache, index: FrameIndex) []u8 {
        return self.buffer[@as(usize, index) * self.page_size ..][0..self.page_size];
    }

    /// Returns the frame holding `page_number`, if cached, and marks it
    /// referenced.
    pub fn lookup(self: *PageCache, page_number: PageNumber) ?FrameIndex {
        const index = self.map.get(page_number) orelse return null;
        self.frames[index].referenced = true;
        return index;
    }

    pub fn pin(self: *PageCache, index: FrameIndex) void {
        self.frames[index].pin_count += 1;
    }

    pub fn unpin(self: *PageCache, index: FrameIndex) void {
        std.debug.assert(self.frames[index].pin_count > 0);
        self.frames[index].pin_count -= 1;
    }

    pub fn markDirty(self: *PageCache, index: FrameIndex) void {
        std.debug.assert(self.frames[index].in_use);
        self.frames[index].dirty = true;
    }

    /// Picks a frame to reuse: an empty one if any, otherwise the first
    /// unpinned frame the clock hand reaches without its referenced bit.
    /// The caller must write the frame back if it is dirty, then call
    /// `install`.
    pub fn victim(self: *PageCache) Error!FrameIndex {
        const count = self.capacity();
        // Two full sweeps: the first may only clear referenced bits.
        const max_steps = count * 2;
        var steps: u32 = 0;
        while (steps < max_steps) : (steps += 1) {
            const index = self.clock_hand;
            self.clock_hand = (self.clock_hand + 1) % count;
            const frame = &self.frames[index];
            if (!frame.in_use) return index;
            if (frame.pin_count > 0) continue;
            if (frame.referenced) {
                frame.referenced = false;
                continue;
            }
            return index;
        }
        return error.CacheFull;
    }

    /// Makes `index` hold `page_number`, dropping whatever it held. The
    /// frame starts pinned once, clean and referenced. The caller fills in
    /// the bytes.
    pub fn install(self: *PageCache, index: FrameIndex, page_number: PageNumber) void {
        const frame = &self.frames[index];
        std.debug.assert(frame.pin_count == 0);
        std.debug.assert(!frame.dirty);
        if (frame.in_use) self.removeMapping(frame.page_number);
        frame.* = .{
            .page_number = page_number,
            .pin_count = 1,
            .in_use = true,
            .referenced = true,
        };
        // Capacity was reserved for every frame in init.
        self.map.putAssumeCapacity(page_number, index);
    }

    /// Drops the page in `index`; the frame becomes empty.
    pub fn discard(self: *PageCache, index: FrameIndex) void {
        const frame = &self.frames[index];
        std.debug.assert(frame.pin_count == 0);
        if (frame.in_use) self.removeMapping(frame.page_number);
        frame.* = .{};
    }

    fn removeMapping(self: *PageCache, page_number: PageNumber) void {
        _ = self.map.remove(page_number);
        self.removals += 1;
        // Rehashing costs O(capacity), so doing it once per capacity
        // removals keeps eviction O(1) amortized.
        if (self.removals >= self.capacity()) {
            self.map.rehash(@as(std.hash_map.AutoContext(PageNumber), .{}));
            self.removals = 0;
        }
    }

    pub fn pinnedCount(self: *const PageCache) u32 {
        var pinned: u32 = 0;
        for (self.frames) |frame| {
            if (frame.pin_count > 0) pinned += 1;
        }
        return pinned;
    }
};

const testing = std.testing;
const test_page_size = format.min_page_size;

test "lookups stay correct across many evictions and rehashes" {
    var cache = try PageCache.init(testing.allocator, test_page_size, min_capacity);
    defer cache.deinit();
    const rounds = min_capacity * 64;
    var page: PageNumber = 1;
    while (page <= rounds) : (page += 1) {
        const index = try cache.victim();
        cache.install(index, page);
        cache.unpin(index);
        try testing.expectEqual(index, cache.lookup(page).?);
    }
    try testing.expectEqual(null, cache.lookup(1));
}

test "cache fills empty frames before evicting" {
    var cache = try PageCache.init(testing.allocator, test_page_size, min_capacity);
    defer cache.deinit();

    var page: PageNumber = 1;
    while (page <= min_capacity) : (page += 1) {
        const index = try cache.victim();
        try testing.expect(!cache.frames[index].in_use);
        cache.install(index, page);
        cache.unpin(index);
    }
    try testing.expectEqual(@as(?FrameIndex, 0), cache.lookup(1));
}

test "cache never evicts pinned frames and reports CacheFull" {
    var cache = try PageCache.init(testing.allocator, test_page_size, min_capacity);
    defer cache.deinit();

    var page: PageNumber = 1;
    while (page <= min_capacity) : (page += 1) {
        cache.install(try cache.victim(), page); // left pinned
    }
    try testing.expectEqual(min_capacity, cache.pinnedCount());
    try testing.expectError(error.CacheFull, cache.victim());

    const index = cache.lookup(3).?;
    cache.unpin(index);
    try testing.expectEqual(index, try cache.victim());
}

test "clock gives referenced frames a second chance" {
    var cache = try PageCache.init(testing.allocator, test_page_size, min_capacity);
    defer cache.deinit();

    var page: PageNumber = 1;
    while (page <= min_capacity) : (page += 1) {
        const index = try cache.victim();
        cache.install(index, page);
        cache.unpin(index);
    }
    // All frames are referenced after install. The first sweep clears the
    // bits; touching page 1 again protects it, so frame 1 (page 2) goes.
    for (cache.frames) |*frame| frame.referenced = false;
    _ = cache.lookup(1);
    const victim_index = try cache.victim();
    try testing.expectEqual(@as(PageNumber, 2), cache.frames[victim_index].page_number);
}

test "install replaces the previous mapping and discard empties a frame" {
    var cache = try PageCache.init(testing.allocator, test_page_size, min_capacity);
    defer cache.deinit();

    const index = try cache.victim();
    cache.install(index, 5);
    cache.unpin(index);
    cache.install(index, 6);
    cache.unpin(index);
    try testing.expectEqual(@as(?FrameIndex, null), cache.lookup(5));
    try testing.expectEqual(@as(?FrameIndex, index), cache.lookup(6));

    cache.discard(index);
    try testing.expectEqual(@as(?FrameIndex, null), cache.lookup(6));
    try testing.expect(!cache.frames[index].in_use);
}
