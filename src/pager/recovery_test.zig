//! Crash and recovery tests for the pager and WAL.
//!
//! Each scenario runs random transactions against a database in two
//! `MemFile`s, injects an I/O fault at a random point (during a commit,
//! an eviction or a checkpoint), simulates a power loss that tears every
//! unsynced write at sub-page granularity, reopens the database and checks:
//!
//! 1. `open` succeeds: a crash never makes the database unopenable.
//! 2. The recovered state is exactly one of the states the guarantees
//!    allow, never a mix of transactions:
//!    * `synchronous = full`: the last commit that returned, or the
//!      transaction that was in flight (its commit frame may have landed).
//!    * `synchronous = normal`: any committed state at or after the last
//!      point the log was synced (a checkpoint), or the in-flight one.
//! 3. The recovered database accepts new transactions and survives a
//!    second reopen.
//! 4. Both times every page is whole and is either live or on the freelist,
//!    never both (`checkIntegrity`).

const std = @import("std");
const format = @import("format.zig");
const cache_mod = @import("cache.zig");
const pager_mod = @import("pager.zig");
const vfs = @import("../os/vfs.zig");

const testing = std.testing;
const PageNumber = format.PageNumber;
const Pager = pager_mod.Pager;
const Options = pager_mod.Options;
const TestFiles = pager_mod.TestFiles;

const page_size = format.min_page_size;
/// Tear at a quarter page so single pages and frames can be torn.
const tear_sector_size = page_size / 4;
const autocheckpoint_frames = 24;
const max_transactions = 24;
const max_operations_per_transaction = 6;
/// Fault points are drawn from this many upcoming I/O calls.
const max_fault_delay = 40;

/// A database state: live pages and the pattern seed each holds, plus the
/// page count (live pages + free pages + header page) without any cut at a
/// checkpoint.
const State = struct {
    pages: std.AutoArrayHashMapUnmanaged(PageNumber, u64) = .empty,
    page_count: PageNumber = 1,

    fn clone(self: *const State) !State {
        return .{ .pages = try self.pages.clone(testing.allocator), .page_count = self.page_count };
    }

    fn deinit(self: *State) void {
        self.pages.deinit(testing.allocator);
    }

    /// True if the pager's committed content equals this state.
    fn matches(self: *const State, pager: *Pager) !bool {
        // A checkpoint cuts free pages off the end, whenever it runs.
        if (pager.pageCount() > self.page_count) return false;
        if (pager.pageCount() - 1 != self.pages.count() + pager.freePageCount()) return false;
        var it = self.pages.iterator();
        while (it.next()) |entry| {
            var page = pager.get(entry.key_ptr.*) catch return false;
            defer page.release();
            if (page.pageType() != pager_mod.test_page_type) return false;
            if (!try pager_mod.matchesPattern(page.payload(), entry.value_ptr.*)) return false;
        }
        return true;
    }
};

/// Reads every page of the database: each has a valid checksum and is either
/// a live page or on the freelist exactly once.
fn checkIntegrity(pager: *Pager) !void {
    var is_free = try std.DynamicBitSetUnmanaged.initEmpty(testing.allocator, pager.pageCount());
    defer is_free.deinit(testing.allocator);
    var next = pager.header.freelist_head;
    for (0..pager.freePageCount()) |_| {
        // A repeated page means a chain with a cycle.
        if (next == format.null_page or next >= pager.pageCount() or is_free.isSet(next)) return error.CorruptFreelist;
        is_free.set(next);
        var page = try pager.get(next);
        defer page.release();
        next = format.FreelistPage.next(page.bytes());
    }
    if (next != format.null_page) return error.CorruptFreelist;
    var number: PageNumber = 1;
    while (number < pager.pageCount()) : (number += 1) {
        var page = try pager.get(number);
        defer page.release();
        const expected: format.PageType = if (is_free.isSet(number)) .freelist else pager_mod.test_page_type;
        try testing.expectEqual(expected, page.pageType());
    }
}

const Scenario = struct {
    random: std.Random,
    synchronous: pager_mod.Synchronous,
    files: TestFiles,
    /// Committed states, oldest first.
    history: std.ArrayList(State) = .empty,
    /// Index into `history` of the oldest state recovery may return.
    durable_floor: usize = 0,
    /// The transaction being built when the fault hit, if any.
    in_flight: ?State = null,

    fn init(random: std.Random, synchronous: pager_mod.Synchronous) Scenario {
        return .{ .random = random, .synchronous = synchronous, .files = TestFiles.init() };
    }

    fn deinit(self: *Scenario) void {
        for (self.history.items) |*state| state.deinit();
        self.history.deinit(testing.allocator);
        if (self.in_flight) |*state| state.deinit();
        self.files.deinit();
    }

    fn options(self: *const Scenario) Options {
        return .{
            .page_size = page_size,
            .cache_pages = cache_mod.min_capacity,
            .synchronous = self.synchronous,
            .autocheckpoint_frames = autocheckpoint_frames,
        };
    }

    fn latest(self: *Scenario) *State {
        return &self.history.items[self.history.items.len - 1];
    }

    fn recordCommit(self: *Scenario, state: State, checkpointed: bool) !void {
        try self.history.append(testing.allocator, state);
        const newest = self.history.items.len - 1;
        if (self.synchronous == .full or checkpointed) self.durable_floor = newest;
    }

    /// Arms one fault on a random file at a random upcoming I/O call.
    fn armFault(self: *Scenario) void {
        const target = if (self.random.boolean()) &self.files.db else &self.files.wal;
        const delay = self.random.uintLessThan(u64, max_fault_delay);
        switch (self.random.uintLessThan(u8, 2)) {
            0 => target.faults.fail_writes_after = target.stats.writes + delay,
            else => target.faults.fail_syncs_after = target.stats.syncs + delay,
        }
    }

    fn run(self: *Scenario) !void {
        {
            var pager = try self.files.create(self.options());
            defer pager.deinit();
            try self.history.append(testing.allocator, .{});

            // The fault is armed at a random transaction and stays armed
            // until it fires, so faults land inside commits, evictions and
            // checkpoints alike. If it never fires, the crash still happens
            // after the last transaction, with unsynced writes in flight.
            const arm_at = self.random.uintLessThan(u32, max_transactions);
            var transaction: u32 = 0;
            while (transaction < max_transactions) : (transaction += 1) {
                if (transaction == arm_at) self.armFault();
                const stop = self.runTransaction(&pager) catch |err| switch (err) {
                    error.InputOutput => break,
                    else => return err,
                };
                if (stop) break;
            }
            // Leave the pager without committing; release nothing pinned.
            self.files.db.faults = .{};
            self.files.wal.faults = .{};
            if (pager.cache.pinnedCount() != 0) return error.TestUnexpectedResult;
        }

        try self.files.db.crash(.{ .tear = .{ .random = self.random, .sector_size = tear_sector_size } });
        try self.files.wal.crash(.{ .tear = .{ .random = self.random, .sector_size = tear_sector_size } });

        var pager = try self.files.open(self.options());
        defer pager.deinit();
        try self.expectAllowedState(&pager);
        try checkIntegrity(&pager);

        // The recovered database keeps working.
        const seed = self.random.int(u64);
        var page = try pager.allocate(pager_mod.test_page_type);
        const number = page.number;
        pager_mod.fillPattern(page.payload(), seed);
        page.release();
        try pager.commit();
        try pager.checkpoint();
        pager.deinit();
        pager = try self.files.open(self.options());
        var again = try pager.get(number);
        defer again.release();
        try testing.expect(try pager_mod.matchesPattern(again.payload(), seed));
        try checkIntegrity(&pager);
    }

    /// Runs one random transaction, then commits it (or, rarely, rolls it
    /// back). Returns true if the scenario should stop: an automatic
    /// checkpoint failed after the commit succeeded. Other I/O errors
    /// propagate after recording the in-flight state.
    fn runTransaction(self: *Scenario, pager: *Pager) !bool {
        var state = try self.latest().clone();
        var owned = true;
        defer if (owned) state.deinit();
        errdefer if (owned) {
            if (self.in_flight) |*old| old.deinit();
            self.in_flight = state;
            owned = false;
        };
        const operations = 1 + self.random.uintLessThan(u32, max_operations_per_transaction);
        var i: u32 = 0;
        while (i < operations) : (i += 1) try self.randomOperation(pager, &state);

        const rollback_one_in = 8;
        if (self.random.uintLessThan(u32, rollback_one_in) == 0) {
            try pager.rollback();
            return false;
        }
        const checkpoints_before = pager.checkpoint_count;
        try pager.commit();
        const checkpoint_failed = pager.last_checkpoint_error != null;
        owned = false;
        try self.recordCommit(state, pager.checkpoint_count > checkpoints_before);
        return checkpoint_failed;
    }

    fn randomOperation(self: *Scenario, pager: *Pager, state: *State) !void {
        const Operation = enum { allocate, rewrite, free };
        switch (self.random.enumValue(Operation)) {
            .allocate => {
                const seed = self.random.int(u64);
                var page = try pager.allocate(pager_mod.test_page_type);
                defer page.release();
                pager_mod.fillPattern(page.payload(), seed);
                try state.pages.put(testing.allocator, page.number, seed);
                state.page_count = pager.pageCount();
            },
            .rewrite => if (state.pages.count() > 0) {
                const index = self.random.uintLessThan(usize, state.pages.count());
                var page = try pager.get(state.pages.keys()[index]);
                defer page.release();
                const seed = self.random.int(u64);
                pager_mod.fillPattern(page.payload(), seed);
                page.markDirty();
                state.pages.values()[index] = seed;
            },
            .free => if (state.pages.count() > 0) {
                const index = self.random.uintLessThan(usize, state.pages.count());
                try pager.free(state.pages.keys()[index]);
                state.pages.swapRemoveAt(index);
            },
        }
    }

    fn expectAllowedState(self: *Scenario, pager: *Pager) !void {
        for (self.history.items[self.durable_floor..]) |*state| {
            if (try state.matches(pager)) return;
        }
        if (self.in_flight) |*state| {
            if (try state.matches(pager)) return;
        }
        std.debug.print("recovered state matches no allowed state (floor {d} of {d})\n", .{ self.durable_floor, self.history.items.len });
        return error.TestUnexpectedResult;
    }
};

fn runScenarios(synchronous: pager_mod.Synchronous, first_seed: u64, count: u64) !void {
    var seed = first_seed;
    while (seed < first_seed + count) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        var scenario = Scenario.init(prng.random(), synchronous);
        defer scenario.deinit();
        scenario.run() catch |err| {
            std.debug.print("crash scenario failed: synchronous={s} seed={d}\n", .{ @tagName(synchronous), seed });
            return err;
        };
    }
}

const scenarios_per_mode = 150;

test "crash recovery: synchronous=full never loses a returned commit" {
    try runScenarios(.full, 1, scenarios_per_mode);
}

test "crash recovery: synchronous=normal recovers a consistent committed prefix" {
    try runScenarios(.normal, 10_000, scenarios_per_mode);
}
