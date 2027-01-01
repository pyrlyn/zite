//! Crash tests of storage-rel trees. Every one ends with the integrity check
//! of the recovered store and a comparison with the states the durability
//! level allows.
//!
//! ZID Engine: the scenarios of src/pager/recovery_test.zig one level up.
//! Random transactions on several trees run on two `MemFile`s, an I/O fault
//! fires at a random write or sync (in a page split, an eviction, a commit
//! or a checkpoint), then a power loss tears every unsynced write.
//!
//! LMDB Engine: LMDB does its own I/O, so no fault can be injected. The test
//! takes the data file as a killed process would leave it, before, during
//! and after a transaction, and opens the copy.

const std = @import("std");
const storage = @import("../api.zig");
const tree_mod = @import("tree.zig");
const model_mod = @import("test_model.zig");
const cache_mod = @import("../../pager/cache.zig");
const format = @import("../../pager/format.zig");
const vfs = @import("../../os/vfs.zig");

const testing = std.testing;
const zid = storage.zid;
const Tree = tree_mod.Tree;
const Key = model_mod.Key;
const Value = model_mod.Value;
const Model = model_mod.Model;

const page_size = format.min_page_size;
/// Tear at a quarter page so single pages and frames can be torn.
const tear_sector_size = page_size / 4;
/// Entries before the first random transaction: a tree of several levels.
const initial_entries = 80;
const autocheckpoint_frames = 48;
const max_transactions = 20;
const max_operations = 12;
/// Fault points are drawn from this many upcoming I/O calls.
const max_fault_delay = 12;
const abort_one_in = 8;
const max_key = 60;

/// Changes one random entry, mostly adding, in the trees and in the model.
fn randomChange(random: std.Random, txn: storage.Txn, model: *Model, max_entry: usize) !void {
    const delete_one_in = 3;
    if (model.entries.items.len > 0 and random.uintLessThan(u32, delete_one_in) == 0) {
        const index = random.uintLessThan(usize, model.entries.items.len);
        const entry = &model.entries.items[index];
        const tree = try Tree.init(txn, entry.tree);
        try testing.expect(try tree.delete(entry.key.bytes()));
        model.remove(index);
        return;
    }
    const id = model_mod.tree_ids[random.uintLessThan(usize, model_mod.tree_ids.len)];
    const tree = try Tree.init(txn, id);
    const key = Key.random(random, max_key);
    const value = Value.random(random, max_entry - tree_mod.prefix_len - key.len);
    var buffer: [Value.max_len]u8 = undefined;
    try tree.put(key.bytes(), value.write(&buffer));
    try model.put(id, key, value);
}

const Scenario = struct {
    random: std.Random,
    durability: storage.Durability,
    main: vfs.MemFile,
    log: vfs.MemFile,
    /// Committed states, oldest first.
    history: std.ArrayList(Model) = .empty,
    /// Index into `history` of the oldest state recovery may return.
    durable_floor: usize = 0,
    /// The transaction that was open or committing when the fault hit.
    in_flight: ?Model = null,

    fn init(random: std.Random, durability: storage.Durability) Scenario {
        return .{
            .random = random,
            .durability = durability,
            .main = vfs.MemFile.init(testing.allocator),
            .log = vfs.MemFile.init(testing.allocator),
        };
    }

    fn deinit(self: *Scenario) void {
        for (self.history.items) |*model| model.deinit();
        self.history.deinit(testing.allocator);
        if (self.in_flight) |*model| model.deinit();
        self.main.deinit();
        self.log.deinit();
    }

    fn open(self: *Scenario) !*zid.Store {
        return zid.Store.openFiles(.{
            .allocator = testing.allocator,
            .io = testing.io,
            .path = "",
            .engine = .zid,
            .durability = self.durability,
            .page_size = page_size,
            .cache_pages = cache_mod.min_capacity,
            .autocheckpoint_frames = autocheckpoint_frames,
        }, self.main.file(), self.log.file());
    }

    /// Frees a store without what `close` does to the files, as a process
    /// that died.
    fn abandon(store: *zid.Store) void {
        store.pager.deinit();
        testing.allocator.destroy(store);
    }

    fn armFault(self: *Scenario) void {
        const target = if (self.random.boolean()) &self.main else &self.log;
        const delay = self.random.uintLessThan(u64, max_fault_delay);
        if (self.random.boolean()) {
            target.faults.fail_writes_after = target.stats.writes + delay;
        } else {
            target.faults.fail_syncs_after = target.stats.syncs + delay;
        }
    }

    /// Returns true if the fault fired before the power loss.
    fn run(self: *Scenario) !bool {
        var faulted = false;
        {
            const store = try self.open();
            defer abandon(store);
            try self.history.append(testing.allocator, .{});
            _ = try self.transaction(store, initial_entries);
            const arm_at = self.random.uintLessThan(u32, max_transactions);
            for (0..max_transactions) |i| {
                if (i == arm_at) self.armFault();
                const operations = self.random.intRangeAtMost(usize, 1, max_operations);
                faulted = self.transaction(store, operations) catch |err| switch (err) {
                    error.StorageFailure => true,
                    else => return err,
                };
                if (faulted) break;
            }
            self.main.faults = .{};
            self.log.faults = .{};
        }

        const tear: vfs.MemFile.CrashMode = .{ .tear = .{ .random = self.random, .sector_size = tear_sector_size } };
        try self.main.crash(tear);
        try self.log.crash(tear);

        var recovered: Model = undefined;
        {
            const store = try self.open();
            defer store.close();
            recovered = try (try self.expectAllowedState(store)).clone();
        }
        defer recovered.deinit();
        // The recovered database takes new transactions and reopens.
        {
            const store = try self.open();
            defer store.close();
            const txn = try (storage.Store{ .zid = store }).begin(.write);
            errdefer txn.abort();
            for (0..max_operations) |_| try randomChange(self.random, txn, &recovered, store.max_entry);
            try txn.commit();
        }
        const store = try self.open();
        defer store.close();
        const txn = try (storage.Store{ .zid = store }).begin(.read);
        defer txn.abort();
        try testing.expect(try recovered.matches(txn));
        return faulted;
    }

    /// Runs one random transaction and commits it or, rarely, aborts it.
    /// Returns true if an automatic checkpoint failed after the commit. An
    /// I/O error is returned after recording the state in flight.
    fn transaction(self: *Scenario, store: *zid.Store, operations: usize) !bool {
        var model = try self.history.items[self.history.items.len - 1].clone();
        errdefer {
            if (self.in_flight) |*old| old.deinit();
            self.in_flight = model;
        }
        const checkpoints_before = store.pager.checkpoint_count;
        const txn = try (storage.Store{ .zid = store }).begin(.write);
        {
            errdefer txn.abort();
            for (0..operations) |_| try randomChange(self.random, txn, &model, store.max_entry);
        }
        if (self.history.items.len > 1 and self.random.uintLessThan(u32, abort_one_in) == 0) {
            txn.abort();
            model.deinit();
            return false;
        }
        try txn.commit();
        try self.history.append(testing.allocator, model);
        if (self.durability == .full or store.pager.checkpoint_count > checkpoints_before) {
            self.durable_floor = self.history.items.len - 1;
        }
        return store.pager.last_checkpoint_error != null;
    }

    fn expectAllowedState(self: *Scenario, store: *zid.Store) !*const Model {
        const txn = try (storage.Store{ .zid = store }).begin(.read);
        defer txn.abort();
        for (self.history.items[self.durable_floor..]) |*model| {
            if (try model.matches(txn)) return model;
        }
        if (self.in_flight) |*model| {
            if (try model.matches(txn)) return model;
        }
        std.debug.print("recovered trees match no allowed state (floor {d} of {d})\n", .{ self.durable_floor, self.history.items.len });
        return error.TestUnexpectedResult;
    }
};

const scenarios_per_level = 100;

fn runScenarios(durability: storage.Durability, first_seed: u64) !void {
    var faulted: usize = 0;
    for (first_seed..first_seed + scenarios_per_level) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var scenario = Scenario.init(prng.random(), durability);
        defer scenario.deinit();
        const hit = scenario.run() catch |err| {
            std.debug.print("tree crash scenario failed: durability {t}, seed {d}\n", .{ durability, seed });
            return err;
        };
        faulted += @intFromBool(hit);
    }
    // Many scenarios must crash inside an I/O call, not after the last one.
    try testing.expect(faulted > scenarios_per_level / 4);
}

test "crash: full durability never loses a returned commit" {
    try runScenarios(.full, 1);
}

test "crash: normal durability recovers a committed state" {
    try runScenarios(.normal, 10_000);
}

test "crash: an LMDB file of a killed process holds the last commit" {
    if (!storage.lmdb_enabled) return error.SkipZigTest;
    const transactions = 12;
    const map_size: usize = 16 << 20;
    const max_entry = 400;
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [2][256]u8 = undefined;
    var paths: [2][:0]const u8 = undefined;
    for (&paths, &path_buffer, [_][]const u8{ "db", "copy" }) |*path, *buffer, name| {
        const written = try std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/{s}\x00", .{ &tmp.sub_path, name });
        path.* = written[0 .. written.len - 1 :0];
    }
    const config: storage.Config = .{
        .allocator = testing.allocator,
        .io = testing.io,
        .path = paths[0],
        .engine = .lmdb,
        .durability = .off,
        .map_size = map_size,
    };
    var copy_config = config;
    copy_config.path = paths[1];

    const store = try storage.Store.open(config);
    defer store.close();
    var committed: Model = .{};
    defer committed.deinit();
    for (0..transactions) |_| {
        var model = try committed.clone();
        errdefer model.deinit();
        const txn = try store.begin(.write);
        {
            errdefer txn.abort();
            for (0..max_operations) |_| try randomChange(random, txn, &model, max_entry);
            // Killed with the transaction open: nothing of it is there.
            try expectCopyMatches(paths, copy_config, &committed);
        }
        try txn.commit();
        committed.deinit();
        committed = model;
        try expectCopyMatches(paths, copy_config, &committed);
    }
}

fn expectCopyMatches(paths: [2][:0]const u8, copy_config: storage.Config, expected: *const Model) !void {
    const cwd = std.Io.Dir.cwd();
    {
        var source = try vfs.OsFile.open(testing.io, cwd, paths[0], .{ .mode = .open_existing, .lock = false });
        defer source.close();
        const bytes = try testing.allocator.alloc(u8, @intCast(try source.file().length()));
        defer testing.allocator.free(bytes);
        try source.file().readExactAt(bytes, 0);
        var copy = try vfs.OsFile.open(testing.io, cwd, paths[1], .{ .mode = .open_or_create, .lock = false });
        defer copy.close();
        try copy.file().setLength(0);
        try copy.file().writeAt(bytes, 0);
    }
    const store = try storage.Store.open(copy_config);
    defer store.close();
    const txn = try store.begin(.read);
    defer txn.abort();
    try testing.expect(try expected.matches(txn));
}
