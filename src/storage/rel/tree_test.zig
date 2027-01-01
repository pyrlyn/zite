//! Tests of storage-rel trees on every compiled-in engine: the contract,
//! the limits, and a property test that compares random operations with a
//! model and checks the tree invariants after them. Crash tests are in
//! crash_test.zig.

const std = @import("std");
const storage = @import("../api.zig");
const tree_mod = @import("tree.zig");
const model_mod = @import("test_model.zig");
const format = @import("../../pager/format.zig");

const testing = std.testing;
const Tree = tree_mod.Tree;
const Entry = tree_mod.Entry;
const Key = model_mod.Key;
const Value = model_mod.Value;
const Model = model_mod.Model;

/// One way to run the trees: an engine and, for the ZID Engine, a page size.
/// The smallest page gives deep trees from few keys.
const Setup = struct {
    engine: storage.EngineKind,
    page_size: u32 = storage.default_page_size,

    /// Longest tree key plus value the engine takes, or null if only the map
    /// limits it.
    fn maxEntry(self: Setup) ?usize {
        return switch (self.engine) {
            .lmdb => null,
            .zid => storage.zid.maxEntrySize(self.page_size) - tree_mod.prefix_len,
        };
    }
};

const zid_setups = [_]Setup{
    .{ .engine = .zid, .page_size = format.min_page_size },
    .{ .engine = .zid },
};
const setups: []const Setup = if (storage.lmdb_enabled) &([_]Setup{.{ .engine = .lmdb }} ++ zid_setups) else &zid_setups;

const Fixture = struct {
    tmp: testing.TmpDir,
    path_buffer: [max_path]u8 = undefined,
    path_len: usize = 0,
    setup: Setup,

    const max_path = 256;
    const map_size: usize = 64 << 20;
    const cache_pages = 16;

    fn init(setup: Setup) Fixture {
        var self: Fixture = .{ .tmp = testing.tmpDir(.{}), .setup = setup };
        const written = std.fmt.bufPrint(&self.path_buffer, ".zig-cache/tmp/{s}/db\x00", .{&self.tmp.sub_path}) catch unreachable;
        self.path_len = written.len - 1;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    fn open(self: *Fixture) !storage.Store {
        return storage.Store.open(.{
            .allocator = testing.allocator,
            .io = testing.io,
            .path = self.path_buffer[0..self.path_len :0],
            .engine = self.setup.engine,
            .durability = .off,
            .map_size = map_size,
            .page_size = self.setup.page_size,
            .cache_pages = cache_pages,
        });
    }
};

/// Runs `body` in a write transaction of a fresh store, on every setup.
fn onEverySetup(body: *const fn (txn: storage.Txn, setup: Setup) anyerror!void) !void {
    for (setups) |setup| {
        var fixture = Fixture.init(setup);
        defer fixture.deinit();
        const store = try fixture.open();
        defer store.close();
        const txn = try store.begin(.write);
        defer txn.abort();
        body(txn, setup) catch |err| {
            std.debug.print("tree test failed: engine {t}, page size {d}\n", .{ setup.engine, setup.page_size });
            return err;
        };
    }
}

fn expectEntry(key: []const u8, value: []const u8, found: ?Entry) !void {
    const entry = found orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u8, key, entry.key);
    try testing.expectEqualSlices(u8, value, entry.value);
}

test "insert, put, get and delete" {
    try onEverySetup(struct {
        fn run(txn: storage.Txn, _: Setup) !void {
            const tree = try Tree.init(txn, 1);
            try testing.expectEqual(null, try tree.get("k"));
            try tree.insert("k", "one");
            try testing.expectError(error.KeyExists, tree.insert("k", "two"));
            try testing.expectEqualStrings("one", (try tree.get("k")).?);
            try tree.put("k", "a longer value");
            try testing.expectEqualStrings("a longer value", (try tree.get("k")).?);
            try tree.insert("empty", "");
            try testing.expectEqualStrings("", (try tree.get("empty")).?);
            try testing.expect(try tree.delete("k"));
            try testing.expect(!try tree.delete("k"));
            try testing.expectEqual(null, try tree.get("k"));
            try tree.insert("k", "back");
            try testing.expectEqualStrings("back", (try tree.get("k")).?);
        }
    }.run);
}

test "trees with neighbouring ids do not see each other" {
    try onEverySetup(struct {
        fn run(txn: storage.Txn, _: Setup) !void {
            for (model_mod.tree_ids) |id| {
                const tree = try Tree.init(txn, id);
                var cursor = try tree.cursor();
                defer cursor.close();
                try testing.expectEqual(null, try cursor.first());
                try testing.expectEqual(null, try cursor.last());
                try testing.expectEqual(null, try cursor.seek("k"));
                try tree.insert("k", std.mem.asBytes(&id));
                try tree.insert("\xff", "high");
                try tree.insert("\x00", "low");
            }
            for (model_mod.tree_ids) |id| {
                const tree = try Tree.init(txn, id);
                var cursor = try tree.cursor();
                defer cursor.close();
                try expectEntry("\x00", "low", try cursor.next());
                try testing.expectEqual(null, try cursor.prev());
                try expectEntry("k", std.mem.asBytes(&id), try cursor.seek("b"));
                try expectEntry("\xff", "high", try cursor.next());
                try testing.expectEqual(null, try cursor.next());
                try testing.expectEqual(null, try cursor.next());
                try testing.expectEqual(null, try cursor.seek("\xff\x00"));
                try expectEntry("\xff", "high", try cursor.last());
            }
            // Emptying one tree leaves the others alone.
            const tree = try Tree.init(txn, model_mod.tree_ids[1]);
            for ([_][]const u8{ "\x00", "k", "\xff" }) |key| try testing.expect(try tree.delete(key));
            const integrity = try tree_mod.checkIntegrity(txn, testing.allocator);
            try testing.expectEqual(model_mod.tree_ids.len - 1, integrity.trees);
        }
    }.run);
}

test "ranges are half-open and stay in their tree" {
    try onEverySetup(struct {
        fn run(txn: storage.Txn, _: Setup) !void {
            for ([_]tree_mod.TreeId{ 1, 2, 3 }) |id| {
                const tree = try Tree.init(txn, id);
                for ([_][]const u8{ "b", "d", "f" }) |key| try tree.insert(key, key);
            }
            const Case = struct { start: ?[]const u8, end: ?[]const u8, keys: []const u8 };
            const cases = [_]Case{
                .{ .start = null, .end = null, .keys = "bdf" },
                .{ .start = "b", .end = "f", .keys = "bd" },
                .{ .start = "c", .end = "e", .keys = "d" },
                .{ .start = "c", .end = null, .keys = "df" },
                .{ .start = null, .end = "d", .keys = "b" },
                .{ .start = "d", .end = "d", .keys = "" },
                .{ .start = "e", .end = "c", .keys = "" },
                .{ .start = "g", .end = null, .keys = "" },
                .{ .start = null, .end = "a", .keys = "" },
            };
            const tree = try Tree.init(txn, 2);
            for (cases) |case| {
                var range = try tree.range(case.start, case.end);
                defer range.close();
                for (case.keys) |*key| try expectEntry(key[0..1], key[0..1], try range.next());
                try testing.expectEqual(null, try range.next());
                try testing.expectEqual(null, try range.next());
            }
        }
    }.run);
}

test "a cursor keeps its place while its tree and others change" {
    try onEverySetup(struct {
        fn run(txn: storage.Txn, _: Setup) !void {
            const tree = try Tree.init(txn, 2);
            const before = try Tree.init(txn, 1);
            const after = try Tree.init(txn, 3);
            for ([_][]const u8{ "b", "d", "f" }) |key| try tree.insert(key, key);
            var cursor = try tree.cursor();
            defer cursor.close();
            try expectEntry("b", "b", try cursor.first());
            try before.insert("z", "z");
            try tree.insert("c", "c");
            try after.insert("a", "a");
            try expectEntry("c", "c", try cursor.next());
            try testing.expect(try tree.delete("d"));
            try expectEntry("f", "f", try cursor.next());
            try expectEntry("c", "c", try cursor.prev());
        }
    }.run);
}

test "key and value limits" {
    try onEverySetup(struct {
        fn run(txn: storage.Txn, setup: Setup) !void {
            try testing.expectError(error.InvalidTreeId, Tree.init(txn, tree_mod.reserved_tree_id));
            const tree = try Tree.init(txn, 1);
            const too_long: [tree_mod.max_key_len + 1]u8 = @splat('k');
            var cursor = try tree.cursor();
            defer cursor.close();
            for ([_][]const u8{ "", &too_long }) |key| {
                try testing.expectError(error.InvalidKey, tree.get(key));
                try testing.expectError(error.InvalidKey, tree.insert(key, ""));
                try testing.expectError(error.InvalidKey, tree.put(key, ""));
                try testing.expectError(error.InvalidKey, tree.delete(key));
                try testing.expectError(error.InvalidKey, cursor.seek(key));
            }
            const buffer: [storage.max_key_len + format.min_page_size]u8 = @splat('v');
            const max_entry = setup.maxEntry() orelse {
                const longest = too_long[0..tree_mod.max_key_len];
                try tree.insert(longest, "v");
                try testing.expectEqualStrings("v", (try tree.get(longest)).?);
                return;
            };
            // The largest entry, with the longest key that the page allows.
            const key = too_long[0..@min(tree_mod.max_key_len, max_entry)];
            const room = @min(max_entry - key.len, buffer.len);
            try tree.insert(key, buffer[0..room]);
            try testing.expectEqualSlices(u8, buffer[0..room], (try tree.get(key)).?);
            // A short key leaves the rest of the entry to the value.
            const value = try testing.allocator.alloc(u8, max_entry);
            defer testing.allocator.free(value);
            @memset(value, 'v');
            try testing.expectError(error.ValueTooLarge, tree.insert("s", value));
            try testing.expectEqual(null, try tree.get("s"));
            try tree.insert("s", value[1..]);
            try testing.expectEqualSlices(u8, value[1..], (try tree.get("s")).?);
        }
    }.run);
}

test "entries outside every tree fail the integrity check" {
    try onEverySetup(struct {
        fn run(txn: storage.Txn, _: Setup) !void {
            for ([_][]const u8{ "abc", "tree", "\x00\x00\x00\x00k" }) |stray| {
                try txn.put(stray, "");
                try testing.expectError(error.Corrupt, tree_mod.checkIntegrity(txn, testing.allocator));
                try testing.expect(try txn.delete(stray));
            }
            _ = try tree_mod.checkIntegrity(txn, testing.allocator);
        }
    }.run);
}

/// Random operations on several trees, compared with a model.
const Property = struct {
    random: std.Random,
    setup: Setup,
    model: Model = .{},

    const transactions = 60;
    const max_operations = 60;
    /// Transactions that mostly add entries, then as many that mostly
    /// delete, so trees grow, split and thin out.
    const phase = 15;
    const abort_one_in = 8;
    const reopen_one_in = 8;
    const max_key = 120;

    fn run(self: *Property) !void {
        var fixture = Fixture.init(self.setup);
        defer fixture.deinit();
        var store = try fixture.open();
        defer store.close();
        for (0..transactions) |i| {
            const growing = i / phase % 2 == 0;
            try self.transaction(store, growing);
            if (self.random.uintLessThan(u32, reopen_one_in) == 0) {
                store.close();
                store = try fixture.open();
            }
            const txn = try store.begin(.read);
            defer txn.abort();
            try testing.expect(try self.model.matches(txn));
        }
        // Drain the store: empty trees are valid too.
        const txn = try store.begin(.write);
        errdefer txn.abort();
        while (self.model.entries.items.len > 0) {
            const index = self.random.uintLessThan(usize, self.model.entries.items.len);
            const entry = &self.model.entries.items[index];
            const tree = try Tree.init(txn, entry.tree);
            try testing.expect(try tree.delete(entry.key.bytes()));
            self.model.remove(index);
        }
        try testing.expect(try self.model.matches(txn));
        try txn.commit();
    }

    fn transaction(self: *Property, store: storage.Store, growing: bool) !void {
        var before = try self.model.clone();
        errdefer before.deinit();
        const txn = try store.begin(.write);
        {
            errdefer txn.abort();
            for (0..self.random.intRangeAtMost(usize, 1, max_operations)) |_| try self.operation(txn, growing);
            // The invariants hold inside the transaction too.
            try testing.expect(try self.model.matches(txn));
        }
        if (self.random.uintLessThan(u32, abort_one_in) == 0) {
            txn.abort();
            self.model.deinit();
            self.model = before;
            return;
        }
        try txn.commit();
        before.deinit();
    }

    fn operation(self: *Property, txn: storage.Txn, growing: bool) !void {
        const id = model_mod.tree_ids[self.random.uintLessThan(usize, model_mod.tree_ids.len)];
        const tree = try Tree.init(txn, id);
        const key = Key.random(self.random, max_key);
        const position = self.model.find(id, key.bytes());
        const change_percent: u32 = if (growing) 80 else 25;
        const roll = self.random.uintLessThan(u32, 100);
        if (roll < change_percent) {
            const limit = if (self.setup.maxEntry()) |max| max - key.len else Value.max_len;
            const value = Value.random(self.random, limit);
            var buffer: [Value.max_len]u8 = undefined;
            const bytes = value.write(&buffer);
            if (self.random.boolean()) {
                try tree.put(key.bytes(), bytes);
            } else if (position.found) {
                return testing.expectError(error.KeyExists, tree.insert(key.bytes(), bytes));
            } else {
                try tree.insert(key.bytes(), bytes);
            }
            try self.model.put(id, key, value);
            return;
        }
        if (roll % 4 == 0) return self.lookUp(tree, &key, position);
        // Mostly delete entries that exist: a random key rarely hits one.
        const of_tree = self.model.ofTree(id);
        if (of_tree.len == 0 or roll % 4 == 1) {
            try testing.expectEqual(position.found, try tree.delete(key.bytes()));
            if (position.found) self.model.remove(position.index);
            return;
        }
        const victim = of_tree[self.random.uintLessThan(usize, of_tree.len)].key;
        try testing.expect(try tree.delete(victim.bytes()));
        self.model.remove(self.model.find(id, victim.bytes()).index);
    }

    /// Reads around `key`: a point seek, a cursor seek and both neighbours.
    fn lookUp(self: *Property, tree: Tree, key: *const Key, position: Model.Position) !void {
        const found = try tree.get(key.bytes());
        if (position.found) {
            var buffer: [Value.max_len]u8 = undefined;
            try testing.expectEqualSlices(u8, self.model.entries.items[position.index].value.write(&buffer), found.?);
        } else {
            try testing.expectEqual(null, found);
        }
        var cursor = try tree.cursor();
        defer cursor.close();
        const at = try cursor.seek(key.bytes());
        try testing.expectEqual(self.expected(tree.id, position.index) != null, at != null);
        if (self.expected(tree.id, position.index)) |entry| {
            try testing.expect(Model.sameEntry(entry, at));
            const previous = if (position.index > 0) self.expected(tree.id, position.index - 1) else null;
            const before = try cursor.prev();
            try testing.expectEqual(previous != null, before != null);
            if (previous) |p| {
                try testing.expect(Model.sameEntry(p, before));
                try testing.expect(Model.sameEntry(entry, try cursor.next()));
            }
        }
    }

    fn expected(self: *const Property, tree: tree_mod.TreeId, index: usize) ?*const Model.ModelEntry {
        if (index >= self.model.entries.items.len) return null;
        const entry = &self.model.entries.items[index];
        return if (entry.tree == tree) entry else null;
    }
};

const property_seeds = 3;

test "property: random operations match a model and keep the tree invariants" {
    for (setups) |setup| {
        for (0..property_seeds) |seed| {
            var prng = std.Random.DefaultPrng.init(seed);
            var property: Property = .{ .random = prng.random(), .setup = setup };
            defer property.model.deinit();
            property.run() catch |err| {
                std.debug.print("property test failed: engine {t}, page size {d}, seed {d}\n", .{ setup.engine, setup.page_size, seed });
                return err;
            };
        }
    }
}
