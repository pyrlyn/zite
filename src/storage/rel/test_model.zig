//! What a store of trees should hold, for the property and crash tests: a
//! sorted list of entries that is compared with the real trees.

const std = @import("std");
const storage = @import("../api.zig");
const tree_mod = @import("tree.zig");

const testing = std.testing;
const TreeId = tree_mod.TreeId;
const Tree = tree_mod.Tree;

/// Ids next to each other, at a byte boundary and at the end of the range.
pub const tree_ids = [_]TreeId{ 1, 2, 0xff, 0x100, 0x7fff_ffff, 0xffff_fffe, 0xffff_ffff };

pub const Key = struct {
    buffer: [tree_mod.max_key_len]u8,
    len: usize,

    /// Keys from a small alphabet: many collisions, many keys that are a
    /// prefix of another one, and bytes at both ends of the order. One in
    /// eight is long, up to `max_len`.
    pub fn random(r: std.Random, max_len: usize) Key {
        const alphabet = [_]u8{ 0x00, 'a', 'b', 'c', 0x7f, 0x80, 0xff };
        const short_len = 6;
        const long_one_in = 8;
        const limit = if (r.uintLessThan(u32, long_one_in) == 0) max_len else @min(short_len, max_len);
        var key: Key = .{ .buffer = undefined, .len = r.intRangeAtMost(usize, 1, limit) };
        for (key.buffer[0..key.len]) |*byte| byte.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        return key;
    }

    pub fn bytes(self: *const Key) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// A value is its length and the seed of its bytes.
pub const Value = struct {
    len: usize,
    seed: u64,

    /// Longest value the tests write.
    pub const max_len = 1200;

    pub fn random(r: std.Random, limit: usize) Value {
        return .{ .len = r.uintAtMost(usize, @min(limit, max_len)), .seed = r.int(u64) };
    }

    pub fn write(self: Value, buffer: *[max_len]u8) []const u8 {
        const seed = std.mem.asBytes(&self.seed);
        for (buffer[0..self.len], 0..) |*byte, i| byte.* = seed[i % seed.len] +% @as(u8, @truncate(i / seed.len));
        return buffer[0..self.len];
    }
};

pub const Model = struct {
    entries: std.ArrayList(ModelEntry) = .empty,

    pub const ModelEntry = struct { tree: TreeId, key: Key, value: Value };
    pub const Position = struct { index: usize, found: bool };

    pub fn deinit(self: *Model) void {
        self.entries.deinit(testing.allocator);
    }

    pub fn clone(self: *const Model) !Model {
        return .{ .entries = try self.entries.clone(testing.allocator) };
    }

    /// Where `key` is, or would go: the first entry not below it.
    pub fn find(self: *const Model, tree: TreeId, key: []const u8) Position {
        var low: usize = 0;
        var high: usize = self.entries.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (compare(&self.entries.items[middle], tree, key) == .lt) low = middle + 1 else high = middle;
        }
        const found = low < self.entries.items.len and compare(&self.entries.items[low], tree, key) == .eq;
        return .{ .index = low, .found = found };
    }

    fn compare(entry: *const ModelEntry, tree: TreeId, key: []const u8) std.math.Order {
        if (entry.tree != tree) return std.math.order(entry.tree, tree);
        return std.mem.order(u8, entry.key.bytes(), key);
    }

    pub fn put(self: *Model, tree: TreeId, key: Key, value: Value) !void {
        const position = self.find(tree, key.bytes());
        if (position.found) {
            self.entries.items[position.index].value = value;
        } else {
            try self.entries.insert(testing.allocator, position.index, .{ .tree = tree, .key = key, .value = value });
        }
    }

    pub fn remove(self: *Model, index: usize) void {
        _ = self.entries.orderedRemove(index);
    }

    /// The entries of one tree.
    pub fn ofTree(self: *const Model, tree: TreeId) []const ModelEntry {
        var first: usize = 0;
        while (first < self.entries.items.len and self.entries.items[first].tree < tree) first += 1;
        var end = first;
        while (end < self.entries.items.len and self.entries.items[end].tree == tree) end += 1;
        return self.entries.items[first..end];
    }

    /// True if the trees hold exactly the entries of the model, read forward
    /// and backward, and nothing else is in the store. Fails if the store
    /// does not pass its integrity check.
    pub fn matches(self: *const Model, txn: storage.Txn) !bool {
        const integrity = try tree_mod.checkIntegrity(txn, testing.allocator);
        if (integrity.entries != self.entries.items.len) return false;
        for (tree_ids) |id| {
            const expected = self.ofTree(id);
            const tree = try Tree.init(txn, id);
            var cursor = try tree.cursor();
            defer cursor.close();
            for (expected) |*entry| {
                if (!sameEntry(entry, try cursor.next())) return false;
            }
            if (try cursor.next() != null) return false;
            var i = expected.len;
            var found = try cursor.last();
            while (i > 0) : (found = try cursor.prev()) {
                i -= 1;
                if (!sameEntry(&expected[i], found)) return false;
            }
            if (found != null) return false;
        }
        return true;
    }

    pub fn sameEntry(expected: *const ModelEntry, found: ?tree_mod.Entry) bool {
        const entry = found orelse return false;
        var buffer: [Value.max_len]u8 = undefined;
        return std.mem.eql(u8, expected.key.bytes(), entry.key) and
            std.mem.eql(u8, expected.value.write(&buffer), entry.value);
    }
};
