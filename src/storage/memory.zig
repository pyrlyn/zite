//! In-memory reference implementation of the storage API.
//!
//! It exists to pin down the API's semantics (it runs the conformance suite
//! like every other store), to serve as a test double for layers above the
//! storage API, and as an in-memory store for temporary databases later.
//! It favours obvious correctness over speed: each collection is a sorted
//! array, and versions share collections copy-on-write.
//!
//! Versions: the store holds the current committed `State`. A read
//! transaction holds a reference to the state it started on. The write
//! transaction works on a new state that shares every collection with the
//! committed one and copies a collection the first time it writes to it.
//! Commit makes the writer's state current; abort drops it.

const std = @import("std");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;

pub const default_limits: api.Limits = .{
    // About a quarter of a 4 KiB page payload: the plan's proposed key limit.
    .max_key_len = 1024,
    // 1 GiB, the plan's proposed value limit.
    .max_value_len = 1 << 30,
    .max_name_len = 255,
};

pub const descriptor: api.Descriptor = .{
    .name = "memory",
    .implementation_version = .{ .major = 0, .minor = 1, .patch = 0 },
    .api_version = api.version,
};

const Entry = struct {
    key: []u8,
    value: []u8,
};

/// One collection's data. Shared between versions until written.
const CollectionData = struct {
    ref_count: u32,
    id: u64,
    name: []u8,
    entries: std.ArrayList(Entry),

    fn create(allocator: Allocator, id: u64, name: []const u8) Allocator.Error!*CollectionData {
        const data = try allocator.create(CollectionData);
        errdefer allocator.destroy(data);
        data.* = .{ .ref_count = 1, .id = id, .name = try allocator.dupe(u8, name), .entries = .empty };
        return data;
    }

    fn clone(self: *const CollectionData, allocator: Allocator) Allocator.Error!*CollectionData {
        const copy = try create(allocator, self.id, self.name);
        errdefer copy.release(allocator);
        try copy.entries.ensureTotalCapacity(allocator, self.entries.items.len);
        for (self.entries.items) |entry| {
            const key = try allocator.dupe(u8, entry.key);
            errdefer allocator.free(key);
            const value = try allocator.dupe(u8, entry.value);
            copy.entries.appendAssumeCapacity(.{ .key = key, .value = value });
        }
        return copy;
    }

    fn release(self: *CollectionData, allocator: Allocator) void {
        self.ref_count -= 1;
        if (self.ref_count != 0) return;
        for (self.entries.items) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        self.entries.deinit(allocator);
        allocator.free(self.name);
        allocator.destroy(self);
    }

    /// Index of the first entry with key >= `key`.
    fn lowerBound(self: *const CollectionData, key: []const u8) usize {
        return std.sort.lowerBound(Entry, self.entries.items, key, compareKey);
    }

    /// Index of the first entry with key > `key`.
    fn upperBound(self: *const CollectionData, key: []const u8) usize {
        return std.sort.upperBound(Entry, self.entries.items, key, compareKey);
    }

    fn find(self: *const CollectionData, key: []const u8) ?usize {
        const index = self.lowerBound(key);
        if (index < self.entries.items.len and std.mem.eql(u8, self.entries.items[index].key, key)) return index;
        return null;
    }

    fn compareKey(key: []const u8, entry: Entry) std.math.Order {
        return std.mem.order(u8, key, entry.key);
    }
};

/// A committed version (or the writer's working version).
const State = struct {
    ref_count: u32,
    next_id: u64,
    collections: std.ArrayList(*CollectionData),

    fn createEmpty(allocator: Allocator) Allocator.Error!*State {
        const state = try allocator.create(State);
        state.* = .{ .ref_count = 1, .next_id = 1, .collections = .empty };
        return state;
    }

    /// A new state sharing every collection with `self`.
    fn fork(self: *const State, allocator: Allocator) Allocator.Error!*State {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        state.* = .{ .ref_count = 1, .next_id = self.next_id, .collections = .empty };
        try state.collections.appendSlice(allocator, self.collections.items);
        for (state.collections.items) |data| data.ref_count += 1;
        return state;
    }

    fn release(self: *State, allocator: Allocator) void {
        self.ref_count -= 1;
        if (self.ref_count != 0) return;
        for (self.collections.items) |data| data.release(allocator);
        self.collections.deinit(allocator);
        allocator.destroy(self);
    }

    fn indexById(self: *const State, id: u64) ?usize {
        for (self.collections.items, 0..) |data, i| {
            if (data.id == id) return i;
        }
        return null;
    }

    fn indexByName(self: *const State, name: []const u8) ?usize {
        for (self.collections.items, 0..) |data, i| {
            if (std.mem.eql(u8, data.name, name)) return i;
        }
        return null;
    }
};

pub const MemoryStore = struct {
    allocator: Allocator,
    limits: api.Limits,
    current: *State,
    writer_open: bool = false,
    open_transactions: u32 = 0,

    pub fn init(allocator: Allocator, limits: api.Limits) Allocator.Error!MemoryStore {
        return .{ .allocator = allocator, .limits = limits, .current = try State.createEmpty(allocator) };
    }

    /// Every transaction must have ended.
    pub fn deinit(self: *MemoryStore) void {
        std.debug.assert(self.open_transactions == 0);
        self.current.release(self.allocator);
        self.* = undefined;
    }

    pub fn store(self: *MemoryStore) api.Store {
        return .{ .ptr = self, .vtable = &store_vtable };
    }

    const store_vtable: api.Store.VTable = .{
        .descriptor = storeDescriptor,
        .limits = storeLimits,
        .beginRead = beginRead,
        .beginWrite = beginWrite,
    };

    fn fromPtr(ptr: *anyopaque) *MemoryStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn storeDescriptor(_: *anyopaque) api.Descriptor {
        return descriptor;
    }

    fn storeLimits(ptr: *anyopaque) api.Limits {
        return fromPtr(ptr).limits;
    }

    fn beginRead(ptr: *anyopaque) api.Error!api.Transaction {
        const self = fromPtr(ptr);
        self.current.ref_count += 1;
        errdefer self.current.release(self.allocator);
        return self.newTransaction(self.current, false);
    }

    fn beginWrite(ptr: *anyopaque) api.Error!api.Transaction {
        const self = fromPtr(ptr);
        if (self.writer_open) return error.WriterBusy;
        const state = try self.current.fork(self.allocator);
        errdefer state.release(self.allocator);
        const transaction = try self.newTransaction(state, true);
        self.writer_open = true;
        return transaction;
    }

    fn newTransaction(self: *MemoryStore, state: *State, writable: bool) api.Error!api.Transaction {
        const txn = try self.allocator.create(Txn);
        txn.* = .{ .store = self, .state = state, .writable = writable };
        self.open_transactions += 1;
        return .{ .ptr = txn, .vtable = &Txn.vtable };
    }
};

const Txn = struct {
    store: *MemoryStore,
    state: *State,
    writable: bool,
    /// Bumped on every write; cursors use it to notice they must re-seek.
    write_version: u64 = 0,
    open_cursors: u32 = 0,

    const vtable: api.Transaction.VTable = .{
        .isWritable = isWritable,
        .commit = commit,
        .abort = abort,
        .createCollection = createCollection,
        .openCollection = openCollection,
        .dropCollection = dropCollection,
        .get = get,
        .put = put,
        .delete = delete,
        .openCursor = openCursor,
        .stats = stats,
    };

    fn fromPtr(ptr: *anyopaque) *Txn {
        return @ptrCast(@alignCast(ptr));
    }

    fn allocator(self: *const Txn) Allocator {
        return self.store.allocator;
    }

    fn isWritable(ptr: *anyopaque) bool {
        return fromPtr(ptr).writable;
    }

    fn end(self: *Txn, publish: bool) void {
        std.debug.assert(self.open_cursors == 0);
        const store = self.store;
        if (self.writable) {
            store.writer_open = false;
            if (publish) {
                store.current.release(store.allocator);
                store.current = self.state;
            } else {
                self.state.release(store.allocator);
            }
        } else {
            self.state.release(store.allocator);
        }
        store.open_transactions -= 1;
        store.allocator.destroy(self);
    }

    fn commit(ptr: *anyopaque) api.Error!void {
        fromPtr(ptr).end(true);
    }

    fn abort(ptr: *anyopaque) void {
        fromPtr(ptr).end(false);
    }

    fn requireWritable(self: *const Txn) api.Error!void {
        if (!self.writable) return error.ReadOnlyTransaction;
    }

    fn collectionData(self: *const Txn, collection: api.Collection) api.Error!*CollectionData {
        const index = self.state.indexById(collection.id) orelse return error.CollectionNotFound;
        return self.state.collections.items[index];
    }

    /// The writer's own copy of a collection, copied on first write.
    fn writableData(self: *Txn, collection: api.Collection) api.Error!*CollectionData {
        const index = self.state.indexById(collection.id) orelse return error.CollectionNotFound;
        const data = self.state.collections.items[index];
        if (data.ref_count == 1) return data;
        const copy = try data.clone(self.allocator());
        data.release(self.allocator());
        self.state.collections.items[index] = copy;
        return copy;
    }

    fn createCollection(ptr: *anyopaque, name: []const u8) api.Error!api.Collection {
        const self = fromPtr(ptr);
        try self.requireWritable();
        try api.checkName(self.store.limits, name);
        if (self.state.indexByName(name) != null) return error.CollectionExists;
        const id = self.state.next_id;
        const data = try CollectionData.create(self.allocator(), id, name);
        errdefer data.release(self.allocator());
        try self.state.collections.append(self.allocator(), data);
        self.state.next_id += 1;
        self.write_version += 1;
        return .{ .id = id };
    }

    fn openCollection(ptr: *anyopaque, name: []const u8) api.Error!api.Collection {
        const self = fromPtr(ptr);
        try api.checkName(self.store.limits, name);
        const index = self.state.indexByName(name) orelse return error.CollectionNotFound;
        return .{ .id = self.state.collections.items[index].id };
    }

    fn dropCollection(ptr: *anyopaque, name: []const u8) api.Error!void {
        const self = fromPtr(ptr);
        try self.requireWritable();
        try api.checkName(self.store.limits, name);
        const index = self.state.indexByName(name) orelse return error.CollectionNotFound;
        const data = self.state.collections.orderedRemove(index);
        data.release(self.allocator());
        self.write_version += 1;
    }

    fn get(ptr: *anyopaque, collection: api.Collection, key: []const u8) api.Error!?[]const u8 {
        const self = fromPtr(ptr);
        try api.checkKey(self.store.limits, key);
        const data = try self.collectionData(collection);
        const index = data.find(key) orelse return null;
        return data.entries.items[index].value;
    }

    fn put(ptr: *anyopaque, collection: api.Collection, key: []const u8, value: []const u8, mode: api.PutMode) api.Error!void {
        const self = fromPtr(ptr);
        try self.requireWritable();
        try api.checkKey(self.store.limits, key);
        try api.checkValue(self.store.limits, value);
        // Check the mode before copying the collection.
        const existing = (try self.collectionData(collection)).find(key);
        switch (mode) {
            .insert => if (existing != null) return error.KeyExists,
            .update => if (existing == null) return error.KeyNotFound,
            .upsert => {},
        }
        const data = try self.writableData(collection);
        const value_copy = try self.allocator().dupe(u8, value);
        errdefer self.allocator().free(value_copy);
        if (existing) |index| {
            const entry = &data.entries.items[index];
            self.allocator().free(entry.value);
            entry.value = value_copy;
        } else {
            const key_copy = try self.allocator().dupe(u8, key);
            errdefer self.allocator().free(key_copy);
            try data.entries.insert(self.allocator(), data.lowerBound(key), .{ .key = key_copy, .value = value_copy });
        }
        self.write_version += 1;
    }

    fn delete(ptr: *anyopaque, collection: api.Collection, key: []const u8) api.Error!bool {
        const self = fromPtr(ptr);
        try self.requireWritable();
        try api.checkKey(self.store.limits, key);
        if ((try self.collectionData(collection)).find(key) == null) return false;
        const data = try self.writableData(collection);
        const entry = data.entries.orderedRemove(data.find(key).?);
        self.allocator().free(entry.key);
        self.allocator().free(entry.value);
        self.write_version += 1;
        return true;
    }

    fn openCursor(ptr: *anyopaque, collection: api.Collection) api.Error!api.Cursor {
        const self = fromPtr(ptr);
        _ = try self.collectionData(collection);
        const cursor = try self.allocator().create(MemCursor);
        cursor.* = .{ .txn = self, .collection = collection };
        self.open_cursors += 1;
        return .{ .ptr = cursor, .vtable = &MemCursor.vtable };
    }

    fn stats(ptr: *anyopaque, collection: api.Collection) api.Error!api.Stats {
        const self = fromPtr(ptr);
        const data = try self.collectionData(collection);
        var result: api.Stats = .{ .entries = data.entries.items.len, .key_bytes = 0, .value_bytes = 0 };
        for (data.entries.items) |entry| {
            result.key_bytes += entry.key.len;
            result.value_bytes += entry.value.len;
        }
        return result;
    }
};

const MemCursor = struct {
    txn: *Txn,
    collection: api.Collection,
    position: Position = .before_first,
    index: usize = 0,
    /// Copy of the current key, so the cursor can find its place again
    /// after a write in its transaction.
    current_key: std.ArrayList(u8) = .empty,
    /// `txn.write_version` when the cursor last positioned itself.
    seen_version: u64 = 0,

    const Position = enum { before_first, on_entry, after_last };

    const vtable: api.Cursor.VTable = .{
        .first = first,
        .last = last,
        .seek = seek,
        .next = next,
        .prev = prev,
        .key = key,
        .value = value,
        .close = close,
    };

    fn fromPtr(ptr: *anyopaque) *MemCursor {
        return @ptrCast(@alignCast(ptr));
    }

    fn data(self: *MemCursor) api.Error!*CollectionData {
        return self.txn.collectionData(self.collection);
    }

    /// Moves to `index` if it exists, otherwise to the given end state.
    fn land(self: *MemCursor, collection: *CollectionData, index: usize, otherwise: Position) api.Error!bool {
        self.seen_version = self.txn.write_version;
        if (index >= collection.entries.items.len) {
            self.position = otherwise;
            self.current_key.clearRetainingCapacity();
            return false;
        }
        self.position = .on_entry;
        self.index = index;
        self.current_key.clearRetainingCapacity();
        try self.current_key.appendSlice(self.txn.allocator(), collection.entries.items[index].key);
        return true;
    }

    fn first(ptr: *anyopaque) api.Error!bool {
        const self = fromPtr(ptr);
        return self.land(try self.data(), 0, .after_last);
    }

    fn last(ptr: *anyopaque) api.Error!bool {
        const self = fromPtr(ptr);
        const collection = try self.data();
        const count = collection.entries.items.len;
        if (count == 0) {
            self.position = .before_first;
            self.seen_version = self.txn.write_version;
            return false;
        }
        return self.land(collection, count - 1, .before_first);
    }

    fn seek(ptr: *anyopaque, target: []const u8, mode: api.SeekMode) api.Error!bool {
        const self = fromPtr(ptr);
        const collection = try self.data();
        const index = collection.lowerBound(target);
        const found = index < collection.entries.items.len and
            (mode == .at_least or std.mem.eql(u8, collection.entries.items[index].key, target));
        return self.land(collection, if (found) index else collection.entries.items.len, .after_last);
    }

    fn next(ptr: *anyopaque) api.Error!bool {
        const self = fromPtr(ptr);
        const collection = try self.data();
        return switch (self.position) {
            .before_first => self.land(collection, 0, .after_last),
            .after_last => false,
            // After a write, entries may have moved: continue from the
            // first key greater than the one the cursor was on.
            .on_entry => self.land(collection, if (self.seen_version == self.txn.write_version)
                self.index + 1
            else
                collection.upperBound(self.current_key.items), .after_last),
        };
    }

    fn prev(ptr: *anyopaque) api.Error!bool {
        const self = fromPtr(ptr);
        const collection = try self.data();
        switch (self.position) {
            .after_last => return last(ptr),
            .before_first => return false,
            .on_entry => {
                const below = if (self.seen_version == self.txn.write_version)
                    self.index
                else
                    collection.lowerBound(self.current_key.items);
                if (below == 0) {
                    self.position = .before_first;
                    self.seen_version = self.txn.write_version;
                    self.current_key.clearRetainingCapacity();
                    return false;
                }
                return self.land(collection, below - 1, .before_first);
            },
        }
    }

    fn currentEntry(self: *MemCursor) Entry {
        std.debug.assert(self.position == .on_entry);
        std.debug.assert(self.seen_version == self.txn.write_version);
        const collection = self.data() catch unreachable;
        return collection.entries.items[self.index];
    }

    fn key(ptr: *anyopaque) []const u8 {
        return fromPtr(ptr).currentEntry().key;
    }

    fn value(ptr: *anyopaque) []const u8 {
        return fromPtr(ptr).currentEntry().value;
    }

    fn close(ptr: *anyopaque) void {
        const self = fromPtr(ptr);
        self.txn.open_cursors -= 1;
        self.current_key.deinit(self.txn.allocator());
        self.txn.allocator().destroy(self);
    }
};

const conformance = @import("conformance.zig");

const MemoryFactory = struct {
    store: MemoryStore,

    pub fn open(self: *MemoryFactory, limits: api.Limits) !api.Store {
        self.store = try MemoryStore.init(std.testing.allocator, limits);
        return self.store.store();
    }

    pub fn close(self: *MemoryFactory) void {
        self.store.deinit();
    }
};

test "memory store passes the storage API conformance suite" {
    var factory: MemoryFactory = undefined;
    try conformance.run(&factory, default_limits);
}
