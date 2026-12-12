//! Storage API: the engine-neutral interface between Zite's storage layer
//! and everything above it.
//!
//! A `Store` is a transactional, ordered key-value store with named
//! collections:
//!
//! * Transactions: one writer at a time, any number of snapshot readers
//!   (decided 2026-12-12). A read transaction sees the store as of its
//!   start; a write transaction sees its own changes. Changes become visible
//!   to new transactions on commit and are discarded on abort.
//! * Collections: named, independent key spaces in one store, created and
//!   dropped inside write transactions, so a single transaction can change
//!   several collections atomically. Tables, indexes and engine-specific
//!   structures (graph adjacency, vector graphs) all map onto collections.
//! * Keys and values are byte strings. Keys are ordered by unsigned
//!   lexicographic byte comparison (`std.mem.order`), which callers make
//!   meaningful with order-preserving key encodings.
//! * Cursors walk a collection in key order in both directions; the full
//!   contract is on `Cursor`.
//!
//! Nothing above this interface may depend on how a store is implemented:
//! the plan's storage engine study compares a Zite B+tree over the pager and
//! WAL with LMDB, and either must fit behind `Store` unchanged.
//!
//! The behaviour every implementation must show is checked by
//! `conformance.zig`; `memory.zig` is the reference implementation.

const std = @import("std");

/// Version of this interface. Implementations record the version they were
/// built against in their `Descriptor`.
///
/// Compatibility rule: the same major version is required. A minor bump only
/// adds optional vtable entries (with a `null` default) or new error-free
/// helpers, so an implementation built against minor `n` works with any host
/// at minor `n` or later. Anything else is a major bump.
pub const version: std.SemanticVersion = .{ .major = 0, .minor = 1, .patch = 0 };

/// True if an implementation built against `built_against` can be used by
/// this host.
pub fn isCompatible(built_against: std.SemanticVersion) bool {
    return built_against.major == version.major and built_against.minor <= version.minor;
}

/// The closed set of errors a store may return. Implementations fold their
/// own errors into it.
pub const Error = error{
    OutOfMemory,
    /// The device or file system failed.
    InputOutput,
    /// The file system is full.
    NoSpaceLeft,
    /// The store has reached its maximum size.
    StoreFull,
    /// Stored data failed a checksum or structural check.
    Corrupt,
    /// A write operation was attempted in a read transaction.
    ReadOnlyTransaction,
    /// `beginWrite` was called while another write transaction is open.
    WriterBusy,
    /// No collection with that name (or the handle's collection was dropped).
    CollectionNotFound,
    /// A collection with that name already exists.
    CollectionExists,
    /// The collection name is empty or longer than `Limits.max_name_len`.
    InvalidName,
    /// `put` with `.insert` found the key already present.
    KeyExists,
    /// `put` with `.update` found no such key.
    KeyNotFound,
    /// The key is empty. Empty keys are not allowed (LMDB refuses them too).
    EmptyKey,
    /// The key is longer than `Limits.max_key_len`.
    KeyTooLarge,
    /// The value is longer than `Limits.max_value_len`.
    ValueTooLarge,
};

/// Size limits of a store. Callers check them before writing to get a clear
/// error early; stores enforce them on every write.
pub const Limits = struct {
    max_key_len: u32,
    max_value_len: u64,
    max_name_len: u32,
};

/// Identifies a store implementation, for the module registry (M3).
pub const Descriptor = struct {
    name: []const u8,
    implementation_version: std.SemanticVersion,
    api_version: std.SemanticVersion,
};

/// How `put` treats an existing or missing key.
pub const PutMode = enum {
    /// Fail with `error.KeyExists` if the key is present.
    insert,
    /// Fail with `error.KeyNotFound` if the key is absent.
    update,
    /// Insert or replace.
    upsert,
};

/// Counts a planner can use. Exact for every store today; a store may later
/// document them as estimates.
pub const Stats = struct {
    entries: u64,
    key_bytes: u64,
    value_bytes: u64,
};

/// A handle to a collection, returned by `createCollection` and
/// `openCollection`. It stays valid across transactions until the
/// collection is dropped; using it after that fails with
/// `error.CollectionNotFound`. A handle obtained in a write transaction that
/// is aborted is invalid if that transaction created the collection.
pub const Collection = struct {
    id: u64,
};

pub const Store = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        descriptor: *const fn (ptr: *anyopaque) Descriptor,
        limits: *const fn (ptr: *anyopaque) Limits,
        beginRead: *const fn (ptr: *anyopaque) Error!Transaction,
        beginWrite: *const fn (ptr: *anyopaque) Error!Transaction,
    };

    pub fn descriptor(self: Store) Descriptor {
        return self.vtable.descriptor(self.ptr);
    }

    pub fn limits(self: Store) Limits {
        return self.vtable.limits(self.ptr);
    }

    /// Starts a read transaction on a snapshot of the last commit.
    pub fn beginRead(self: Store) Error!Transaction {
        return self.vtable.beginRead(self.ptr);
    }

    /// Starts the write transaction. Fails with `error.WriterBusy` if one
    /// is already open.
    pub fn beginWrite(self: Store) Error!Transaction {
        return self.vtable.beginWrite(self.ptr);
    }
};

/// A transaction. Every transaction ends with exactly one `commit` or
/// `abort`; after that the handle and every cursor opened in it are invalid.
/// Close cursors before ending their transaction.
///
/// Slices returned by `get` (and by cursors) stay valid until the next write
/// in the same transaction or the end of the transaction, whichever comes
/// first.
pub const Transaction = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        isWritable: *const fn (ptr: *anyopaque) bool,
        commit: *const fn (ptr: *anyopaque) Error!void,
        abort: *const fn (ptr: *anyopaque) void,
        createCollection: *const fn (ptr: *anyopaque, name: []const u8) Error!Collection,
        openCollection: *const fn (ptr: *anyopaque, name: []const u8) Error!Collection,
        dropCollection: *const fn (ptr: *anyopaque, name: []const u8) Error!void,
        get: *const fn (ptr: *anyopaque, collection: Collection, key: []const u8) Error!?[]const u8,
        put: *const fn (ptr: *anyopaque, collection: Collection, key: []const u8, value: []const u8, mode: PutMode) Error!void,
        delete: *const fn (ptr: *anyopaque, collection: Collection, key: []const u8) Error!bool,
        openCursor: *const fn (ptr: *anyopaque, collection: Collection) Error!Cursor,
        stats: *const fn (ptr: *anyopaque, collection: Collection) Error!Stats,
    };

    pub fn isWritable(self: Transaction) bool {
        return self.vtable.isWritable(self.ptr);
    }

    /// Makes a write transaction's changes visible (and durable, as the
    /// store's durability setting defines). Ends a read transaction. If
    /// commit fails, the transaction has ended and its changes are discarded
    /// unless the store documents otherwise for that error.
    pub fn commit(self: Transaction) Error!void {
        return self.vtable.commit(self.ptr);
    }

    /// Discards every change and ends the transaction.
    pub fn abort(self: Transaction) void {
        self.vtable.abort(self.ptr);
    }

    pub fn createCollection(self: Transaction, name: []const u8) Error!Collection {
        return self.vtable.createCollection(self.ptr, name);
    }

    pub fn openCollection(self: Transaction, name: []const u8) Error!Collection {
        return self.vtable.openCollection(self.ptr, name);
    }

    /// Drops a collection and every entry in it.
    pub fn dropCollection(self: Transaction, name: []const u8) Error!void {
        return self.vtable.dropCollection(self.ptr, name);
    }

    /// Returns the value stored under `key`, or null.
    pub fn get(self: Transaction, collection: Collection, key: []const u8) Error!?[]const u8 {
        return self.vtable.get(self.ptr, collection, key);
    }

    pub fn put(self: Transaction, collection: Collection, key: []const u8, value: []const u8, mode: PutMode) Error!void {
        return self.vtable.put(self.ptr, collection, key, value, mode);
    }

    /// Removes `key`. Returns false if it was not present.
    pub fn delete(self: Transaction, collection: Collection, key: []const u8) Error!bool {
        return self.vtable.delete(self.ptr, collection, key);
    }

    pub fn openCursor(self: Transaction, collection: Collection) Error!Cursor {
        return self.vtable.openCursor(self.ptr, collection);
    }

    pub fn stats(self: Transaction, collection: Collection) Error!Stats {
        return self.vtable.stats(self.ptr, collection);
    }
};

/// How `Cursor.seek` matches.
pub const SeekMode = enum {
    /// Position on `key` itself, or fail.
    exact,
    /// Position on the smallest key greater than or equal to `key`.
    at_least,
};

/// A cursor over one collection in one transaction.
///
/// Contract (checked by `conformance.zig`):
///
/// 1. A cursor is in one of three states: *before the first* entry, *on* an
///    entry, or *after the last* entry. A new cursor is before the first.
/// 2. Every move returns true if the cursor is on an entry afterwards.
///    * `first`/`last` go to the smallest/largest key (false if empty, and
///      the cursor is then after the last/before the first).
///    * `seek(key, .exact)` goes to `key`; `seek(key, .at_least)` goes to the
///      smallest key ≥ `key`. When nothing matches, the cursor is after the
///      last entry.
///    * `next` from *before the first* is `first`; from an entry, the next
///      larger key; from *after the last*, stays there and returns false.
///    * `prev` mirrors `next`: from *after the last* it is `last`; from
///      *before the first* it stays and returns false.
/// 3. `key` and `value` may only be called while on an entry. Their slices
///    stay valid until the cursor moves, the transaction writes, or the
///    transaction ends.
/// 4. Writes in the cursor's own transaction do not invalidate it. The
///    cursor keeps its logical position, the key it was on: afterwards
///    `next` goes to the smallest key greater than that key and `prev` to
///    the largest key smaller than it, whether or not that key still
///    exists, and they see entries inserted in the meantime. `key` and
///    `value` must not be called after such a write until the cursor moves.
/// 5. A cursor in a read transaction sees that transaction's snapshot only.
pub const Cursor = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        first: *const fn (ptr: *anyopaque) Error!bool,
        last: *const fn (ptr: *anyopaque) Error!bool,
        seek: *const fn (ptr: *anyopaque, key: []const u8, mode: SeekMode) Error!bool,
        next: *const fn (ptr: *anyopaque) Error!bool,
        prev: *const fn (ptr: *anyopaque) Error!bool,
        key: *const fn (ptr: *anyopaque) []const u8,
        value: *const fn (ptr: *anyopaque) []const u8,
        close: *const fn (ptr: *anyopaque) void,
    };

    pub fn first(self: Cursor) Error!bool {
        return self.vtable.first(self.ptr);
    }

    pub fn last(self: Cursor) Error!bool {
        return self.vtable.last(self.ptr);
    }

    pub fn seek(self: Cursor, key_bytes: []const u8, mode: SeekMode) Error!bool {
        return self.vtable.seek(self.ptr, key_bytes, mode);
    }

    pub fn next(self: Cursor) Error!bool {
        return self.vtable.next(self.ptr);
    }

    pub fn prev(self: Cursor) Error!bool {
        return self.vtable.prev(self.ptr);
    }

    pub fn key(self: Cursor) []const u8 {
        return self.vtable.key(self.ptr);
    }

    pub fn value(self: Cursor) []const u8 {
        return self.vtable.value(self.ptr);
    }

    pub fn close(self: Cursor) void {
        self.vtable.close(self.ptr);
    }
};

/// One end of a key range.
pub const Bound = struct {
    key: []const u8,
    inclusive: bool,
};

pub const Direction = enum { forward, backward };

/// A bounded scan over a cursor, built only from the cursor primitives so it
/// behaves the same on every store.
pub const Range = struct {
    cursor: Cursor,
    lower: ?Bound,
    upper: ?Bound,
    direction: Direction,
    started: bool = false,
    done: bool = false,

    pub const Entry = struct { key: []const u8, value: []const u8 };

    pub fn init(cursor: Cursor, lower: ?Bound, upper: ?Bound, direction: Direction) Range {
        return .{ .cursor = cursor, .lower = lower, .upper = upper, .direction = direction };
    }

    /// Returns the next entry in range, or null when the range is exhausted.
    pub fn next(self: *Range) Error!?Entry {
        if (self.done) return null;
        const positioned = if (!self.started) try self.start() else switch (self.direction) {
            .forward => try self.cursor.next(),
            .backward => try self.cursor.prev(),
        };
        self.started = true;
        if (!positioned or !self.inRange(self.cursor.key())) {
            self.done = true;
            return null;
        }
        return .{ .key = self.cursor.key(), .value = self.cursor.value() };
    }

    fn start(self: *Range) Error!bool {
        switch (self.direction) {
            .forward => {
                const bound = self.lower orelse return self.cursor.first();
                if (!try self.cursor.seek(bound.key, .at_least)) return false;
                if (!bound.inclusive and std.mem.eql(u8, self.cursor.key(), bound.key)) return self.cursor.next();
                return true;
            },
            .backward => {
                const bound = self.upper orelse return self.cursor.last();
                // Land on the first key above the bound, then step back.
                if (try self.cursor.seek(bound.key, .at_least)) {
                    if (bound.inclusive and std.mem.eql(u8, self.cursor.key(), bound.key)) return true;
                }
                return self.cursor.prev();
            },
        }
    }

    fn inRange(self: *const Range, key: []const u8) bool {
        if (self.lower) |bound| switch (std.mem.order(u8, key, bound.key)) {
            .lt => return false,
            .eq => if (!bound.inclusive) return false,
            .gt => {},
        };
        if (self.upper) |bound| switch (std.mem.order(u8, key, bound.key)) {
            .gt => return false,
            .eq => if (!bound.inclusive) return false,
            .lt => {},
        };
        return true;
    }
};

/// Checks a key against the limits. Stores call this on every write.
pub fn checkKey(limits: Limits, key: []const u8) Error!void {
    if (key.len == 0) return error.EmptyKey;
    if (key.len > limits.max_key_len) return error.KeyTooLarge;
}

pub fn checkValue(limits: Limits, value: []const u8) Error!void {
    if (value.len > limits.max_value_len) return error.ValueTooLarge;
}

pub fn checkName(limits: Limits, name: []const u8) Error!void {
    if (name.len == 0 or name.len > limits.max_name_len) return error.InvalidName;
}

test "version compatibility rule" {
    try std.testing.expect(isCompatible(version));
    try std.testing.expect(isCompatible(.{ .major = version.major, .minor = 0, .patch = 0 }));
    try std.testing.expect(!isCompatible(.{ .major = version.major + 1, .minor = 0, .patch = 0 }));
    try std.testing.expect(!isCompatible(.{ .major = version.major, .minor = version.minor + 1, .patch = 0 }));
}
