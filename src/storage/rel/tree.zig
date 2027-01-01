//! storage-rel trees: the ordered stores behind tables and indexes.
//!
//! A `Tree` is one ordered set of key-value pairs. Every table and every
//! index gets its own, and all of them live in one `storage.Store`, so one
//! transaction can change any number of them atomically. A tree is a key
//! range of the store: the store key is the tree's id followed by the tree's
//! key. The B+tree itself is the storage engine's; this layer never names an
//! engine.
//!
//! Store key: tree id (u32, big-endian), tree key. Big-endian keeps the
//! trees apart and in id order under the store's bytewise order. The layout
//! is provisional like the rest of the file format (docs/plan.md, open
//! question 29).
//!
//! Contract, on top of the storage layer's (docs/storage-rel.md):
//!
//! * Keys are 1 to `max_key_len` bytes and ordered bytewise.
//! * A tree id is chosen by the caller (the catalog, from M2 on) and is not
//!   recorded anywhere: a tree without entries takes no space.
//! * Trees with different ids never see each other's entries.

const std = @import("std");
const storage = @import("../api.zig");

pub const TreeId = u32;

/// Not a valid tree id: kept free until the catalog needs one.
pub const reserved_tree_id: TreeId = 0;

/// Bytes the tree id takes at the front of every store key.
pub const prefix_len: usize = @sizeOf(TreeId);

/// Longest key of a tree.
pub const max_key_len: usize = storage.max_key_len - prefix_len;

pub const Error = storage.Error || error{
    /// `insert` found the key already in the tree.
    KeyExists,
    /// The tree id is `reserved_tree_id`.
    InvalidTreeId,
};

pub const Entry = storage.Entry;

fn prefixOf(id: TreeId) [prefix_len]u8 {
    var prefix: [prefix_len]u8 = undefined;
    std.mem.writeInt(TreeId, &prefix, id, .big);
    return prefix;
}

/// A key as the store holds it.
const StoreKey = struct {
    buffer: [storage.max_key_len]u8,
    len: usize,

    fn init(id: TreeId, key: []const u8) Error!StoreKey {
        if (key.len == 0 or key.len > max_key_len) return error.InvalidKey;
        var self: StoreKey = .{ .buffer = undefined, .len = prefix_len + key.len };
        self.buffer[0..prefix_len].* = prefixOf(id);
        @memcpy(self.buffer[prefix_len..][0..key.len], key);
        return self;
    }

    fn bytes(self: *const StoreKey) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// One tree inside a transaction. Cheap to copy; valid until the
/// transaction ends.
pub const Tree = struct {
    txn: storage.Txn,
    id: TreeId,

    pub fn init(txn: storage.Txn, id: TreeId) Error!Tree {
        if (id == reserved_tree_id) return error.InvalidTreeId;
        return .{ .txn = txn, .id = id };
    }

    /// The value of `key`. The slice stays valid until the next call on the
    /// transaction.
    pub fn get(self: Tree, key: []const u8) Error!?[]const u8 {
        const store_key = try StoreKey.init(self.id, key);
        return self.txn.get(store_key.bytes());
    }

    /// Adds a new entry. Fails with `error.KeyExists`, and changes nothing,
    /// if the key is in the tree already.
    pub fn insert(self: Tree, key: []const u8, value: []const u8) Error!void {
        const store_key = try StoreKey.init(self.id, key);
        if (try self.txn.get(store_key.bytes()) != null) return error.KeyExists;
        return self.txn.put(store_key.bytes(), value);
    }

    /// Adds an entry or replaces its value.
    pub fn put(self: Tree, key: []const u8, value: []const u8) Error!void {
        const store_key = try StoreKey.init(self.id, key);
        return self.txn.put(store_key.bytes(), value);
    }

    /// Returns true if the key was in the tree.
    pub fn delete(self: Tree, key: []const u8) Error!bool {
        const store_key = try StoreKey.init(self.id, key);
        return self.txn.delete(store_key.bytes());
    }

    /// A cursor over this tree only. Close it before the transaction ends.
    pub fn cursor(self: Tree) Error!Cursor {
        return .{ .inner = try self.txn.cursor(), .id = self.id };
    }

    /// The entries with keys in [start, end); either bound is optional.
    /// Close it before the transaction ends. Keeps the bounds, does not copy
    /// them.
    pub fn range(self: Tree, start: ?[]const u8, end: ?[]const u8) Error!Range {
        return .{ .cursor = try self.cursor(), .start = start, .end = end };
    }
};

/// Ordered iteration over one tree. `next` and `prev` on a fresh cursor act
/// like `first` and `last`. A move past either end of the tree returns null;
/// after that `next` and `prev` return null until the cursor is placed again.
/// An entry's slices stay valid until the next call on the cursor or the
/// transaction. In a write transaction the cursor keeps its place across
/// changes to the tree.
pub const Cursor = struct {
    inner: storage.Cursor,
    id: TreeId,
    state: enum { fresh, positioned, done } = .fresh,

    pub fn first(self: *Cursor) Error!?Entry {
        // No entry has the bare prefix as its key: tree keys are not empty.
        const prefix = prefixOf(self.id);
        return self.settle(try self.move(self.inner.seek(&prefix)));
    }

    pub fn last(self: *Cursor) Error!?Entry {
        // The last entry is the one before the first possible key of the
        // next tree id, or the last of the store.
        if (self.id != std.math.maxInt(TreeId)) {
            const next_prefix = prefixOf(self.id + 1);
            if (try self.move(self.inner.seek(&next_prefix)) != null) {
                return self.settle(try self.move(self.inner.prev()));
            }
        }
        return self.settle(try self.move(self.inner.last()));
    }

    /// Positions at the first entry whose key is >= `key`.
    pub fn seek(self: *Cursor, key: []const u8) Error!?Entry {
        const store_key = try StoreKey.init(self.id, key);
        return self.settle(try self.move(self.inner.seek(store_key.bytes())));
    }

    pub fn next(self: *Cursor) Error!?Entry {
        return switch (self.state) {
            .fresh => self.first(),
            .positioned => self.settle(try self.move(self.inner.next())),
            .done => null,
        };
    }

    pub fn prev(self: *Cursor) Error!?Entry {
        return switch (self.state) {
            .fresh => self.last(),
            .positioned => self.settle(try self.move(self.inner.prev())),
            .done => null,
        };
    }

    pub fn close(self: *Cursor) void {
        self.inner.close();
        self.* = undefined;
    }

    /// Passes a move of the store cursor on. A failed move leaves the cursor
    /// without a place.
    fn move(self: *Cursor, result: storage.Error!?Entry) Error!?Entry {
        errdefer self.state = .done;
        return result;
    }

    /// Turns a store entry into one of this tree: strips the prefix, and
    /// ends the iteration at the first entry of another tree.
    fn settle(self: *Cursor, found: ?Entry) ?Entry {
        const prefix = prefixOf(self.id);
        if (found) |entry| {
            if (std.mem.startsWith(u8, entry.key, &prefix)) {
                self.state = .positioned;
                return .{ .key = entry.key[prefix_len..], .value = entry.value };
            }
        }
        self.state = .done;
        return null;
    }
};

/// A half-open key range of one tree, in ascending order. Owns its cursor.
pub const Range = struct {
    cursor: Cursor,
    start: ?[]const u8,
    end: ?[]const u8,
    state: enum { fresh, started, done } = .fresh,

    pub fn next(self: *Range) Error!?Entry {
        const found = switch (self.state) {
            .fresh => if (self.start) |start| try self.cursor.seek(start) else try self.cursor.first(),
            .started => try self.cursor.next(),
            .done => return null,
        };
        self.state = .started;
        if (found) |entry| {
            const end = self.end orelse return entry;
            if (std.mem.order(u8, entry.key, end) == .lt) return entry;
        }
        self.state = .done;
        return null;
    }

    pub fn close(self: *Range) void {
        self.cursor.close();
        self.* = undefined;
    }
};

pub const Integrity = struct {
    /// Entries in all trees.
    entries: u64 = 0,
    /// Trees that hold at least one entry.
    trees: u64 = 0,
};

/// Checks the store as the transaction sees it (`storage.Txn.checkIntegrity`)
/// and that every entry belongs to a tree. Fails with `error.Corrupt`.
/// Reads the whole file.
pub fn checkIntegrity(txn: storage.Txn, allocator: std.mem.Allocator) Error!Integrity {
    const entries = try txn.checkIntegrity(allocator);
    const cursor = try txn.cursor();
    defer cursor.close();
    var result: Integrity = .{};
    var current = reserved_tree_id;
    while (try cursor.next()) |entry| {
        if (entry.key.len <= prefix_len) return error.Corrupt;
        const id = std.mem.readInt(TreeId, entry.key[0..prefix_len], .big);
        if (id == reserved_tree_id) return error.Corrupt;
        if (id != current) result.trees += 1;
        current = id;
        result.entries += 1;
    }
    if (result.entries != entries) return error.Corrupt;
    return result;
}

test {
    _ = @import("tree_test.zig");
    _ = @import("crash_test.zig");
}
