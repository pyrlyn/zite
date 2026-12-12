//! Conformance suite for the storage API.
//!
//! Every `Store` implementation runs `run` from its own tests. The suite is
//! the executable form of the contract written in `api.zig`: transactions,
//! collections, put modes, limits, snapshot isolation, the cursor contract,
//! bounded ranges, statistics, and a randomized comparison with a model.
//!
//! A factory supplies fresh stores:
//!
//! ```zig
//! const Factory = struct {
//!     pub fn open(self: *Factory, limits: api.Limits) !api.Store { ... }
//!     pub fn close(self: *Factory) void { ... }
//! };
//! ```
//!
//! `open` must return an empty store enforcing exactly `limits`; `close`
//! releases it. Every case opens its own store.

const std = @import("std");
const api = @import("api.zig");

const testing = std.testing;

/// Small limits so boundary cases are cheap to reach.
pub const boundary_limits: api.Limits = .{
    .max_key_len = 16,
    .max_value_len = 64,
    .max_name_len = 8,
};

/// Runs every case. `limits` are the limits used by cases that do not test
/// the limits themselves; they must allow at least 16-byte keys, 64-byte
/// values and 8-byte names.
pub fn run(factory: anytype, limits: api.Limits) !void {
    std.debug.assert(limits.max_key_len >= boundary_limits.max_key_len);
    std.debug.assert(limits.max_value_len >= boundary_limits.max_value_len);
    std.debug.assert(limits.max_name_len >= boundary_limits.max_name_len);
    for (cases) |case| {
        const store = try factory.open(if (case.boundary_limits) boundary_limits else limits);
        defer factory.close();
        case.run(store) catch |err| {
            std.debug.print("storage conformance case failed: {s} ({s})\n", .{ case.name, @errorName(err) });
            return err;
        };
    }
}

const Case = struct {
    name: []const u8,
    run: *const fn (store: api.Store) anyerror!void,
    /// Run on a store opened with `boundary_limits`.
    boundary_limits: bool = false,
};

const cases = [_]Case{
    .{ .name = "descriptor", .run = caseDescriptor },
    .{ .name = "collections", .run = caseCollections },
    .{ .name = "collections and transactions", .run = caseCollectionsAndTransactions },
    .{ .name = "put, get, delete", .run = casePutGetDelete },
    .{ .name = "key order", .run = caseKeyOrder },
    .{ .name = "limits", .run = caseLimits, .boundary_limits = true },
    .{ .name = "isolation", .run = caseIsolation },
    .{ .name = "cursor on an empty collection", .run = caseCursorEmpty },
    .{ .name = "cursor moves", .run = caseCursorMoves },
    .{ .name = "cursor stable across writes", .run = caseCursorStableAcrossWrites },
    .{ .name = "cursor snapshot", .run = caseCursorSnapshot },
    .{ .name = "ranges", .run = caseRanges },
    .{ .name = "stats", .run = caseStats },
    .{ .name = "random against model", .run = caseRandomAgainstModel },
};

// --- helpers ---------------------------------------------------------------

/// Creates a collection named `name` and commits it.
fn setupCollection(store: api.Store, name: []const u8) !api.Collection {
    const txn = try store.beginWrite();
    errdefer txn.abort();
    const collection = try txn.createCollection(name);
    try txn.commit();
    return collection;
}

fn putAll(store: api.Store, collection: api.Collection, keys: []const []const u8) !void {
    const txn = try store.beginWrite();
    errdefer txn.abort();
    for (keys) |key| try txn.put(collection, key, key, .upsert);
    try txn.commit();
}

fn expectValue(txn: api.Transaction, collection: api.Collection, key: []const u8, expected: ?[]const u8) !void {
    const actual = try txn.get(collection, key);
    if (expected) |value| {
        try testing.expect(actual != null);
        try testing.expectEqualSlices(u8, value, actual.?);
    } else {
        try testing.expect(actual == null);
    }
}

fn expectCursorAt(cursor: api.Cursor, moved: bool, expected: ?[]const u8) !void {
    if (expected) |key| {
        try testing.expect(moved);
        try testing.expectEqualSlices(u8, key, cursor.key());
    } else {
        try testing.expect(!moved);
    }
}

/// Collects every key in a collection, in cursor order.
fn collectKeys(allocator: std.mem.Allocator, txn: api.Transaction, collection: api.Collection, direction: api.Direction) !std.ArrayList([]u8) {
    var keys: std.ArrayList([]u8) = .empty;
    errdefer freeKeys(allocator, &keys);
    const cursor = try txn.openCursor(collection);
    defer cursor.close();
    var moved = switch (direction) {
        .forward => try cursor.first(),
        .backward => try cursor.last(),
    };
    while (moved) {
        try keys.append(allocator, try allocator.dupe(u8, cursor.key()));
        moved = switch (direction) {
            .forward => try cursor.next(),
            .backward => try cursor.prev(),
        };
    }
    return keys;
}

fn freeKeys(allocator: std.mem.Allocator, keys: *std.ArrayList([]u8)) void {
    for (keys.items) |key| allocator.free(key);
    keys.deinit(allocator);
}

fn expectKeys(txn: api.Transaction, collection: api.Collection, expected: []const []const u8) !void {
    var forward = try collectKeys(testing.allocator, txn, collection, .forward);
    defer freeKeys(testing.allocator, &forward);
    try testing.expectEqual(expected.len, forward.items.len);
    for (expected, forward.items) |want, got| try testing.expectEqualSlices(u8, want, got);

    var backward = try collectKeys(testing.allocator, txn, collection, .backward);
    defer freeKeys(testing.allocator, &backward);
    try testing.expectEqual(expected.len, backward.items.len);
    for (expected, 0..) |want, i| try testing.expectEqualSlices(u8, want, backward.items[expected.len - 1 - i]);
}

// --- cases -----------------------------------------------------------------

fn caseDescriptor(store: api.Store) anyerror!void {
    const descriptor = store.descriptor();
    try testing.expect(descriptor.name.len > 0);
    try testing.expect(api.isCompatible(descriptor.api_version));
}

fn caseCollections(store: api.Store) anyerror!void {
    const txn = try store.beginWrite();
    errdefer txn.abort();
    try testing.expect(txn.isWritable());
    const a = try txn.createCollection("a");
    try testing.expectError(error.CollectionExists, txn.createCollection("a"));
    const b = try txn.createCollection("b");
    try testing.expect(a.id != b.id);
    try testing.expectEqual(a.id, (try txn.openCollection("a")).id);
    try testing.expectError(error.CollectionNotFound, txn.openCollection("missing"));
    try testing.expectError(error.CollectionNotFound, txn.dropCollection("missing"));
    try testing.expectError(error.InvalidName, txn.createCollection(""));

    // Collections are independent key spaces.
    try txn.put(a, "k", "in a", .insert);
    try txn.put(b, "k", "in b", .insert);
    try expectValue(txn, a, "k", "in a");
    try expectValue(txn, b, "k", "in b");

    // A dropped collection's handle stops working; a new one starts empty.
    try txn.dropCollection("a");
    try testing.expectError(error.CollectionNotFound, txn.get(a, "k"));
    try testing.expectError(error.CollectionNotFound, txn.put(a, "k", "v", .upsert));
    try testing.expectError(error.CollectionNotFound, txn.openCursor(a));
    const a2 = try txn.createCollection("a");
    try testing.expect(a2.id != a.id);
    try expectValue(txn, a2, "k", null);
    try txn.commit();

    // Handles stay valid across transactions.
    const reader = try store.beginRead();
    defer reader.abort();
    try testing.expect(!reader.isWritable());
    try expectValue(reader, b, "k", "in b");
    try testing.expectError(error.ReadOnlyTransaction, reader.createCollection("c"));
    try testing.expectError(error.ReadOnlyTransaction, reader.dropCollection("b"));
}

fn caseCollectionsAndTransactions(store: api.Store) anyerror!void {
    _ = try setupCollection(store, "kept");
    {
        const txn = try store.beginWrite();
        _ = try txn.createCollection("lost");
        try txn.dropCollection("kept");
        txn.abort();
    }
    const reader = try store.beginRead();
    defer reader.abort();
    try testing.expectError(error.CollectionNotFound, reader.openCollection("lost"));
    _ = try reader.openCollection("kept");
}

fn casePutGetDelete(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    const txn = try store.beginWrite();
    errdefer txn.abort();

    try txn.put(c, "k", "one", .insert);
    try testing.expectError(error.KeyExists, txn.put(c, "k", "two", .insert));
    try expectValue(txn, c, "k", "one");
    try txn.put(c, "k", "two", .update);
    try expectValue(txn, c, "k", "two");
    try testing.expectError(error.KeyNotFound, txn.put(c, "absent", "x", .update));
    try expectValue(txn, c, "absent", null);
    try txn.put(c, "k", "three", .upsert);
    try txn.put(c, "new", "", .upsert);
    try expectValue(txn, c, "k", "three");
    // Empty values are allowed and distinct from absence.
    try expectValue(txn, c, "new", "");

    try testing.expect(try txn.delete(c, "k"));
    try testing.expect(!try txn.delete(c, "k"));
    try expectValue(txn, c, "k", null);
    try txn.commit();

    const reader = try store.beginRead();
    defer reader.abort();
    try expectValue(reader, c, "new", "");
    try testing.expectError(error.ReadOnlyTransaction, reader.put(c, "x", "y", .upsert));
    try testing.expectError(error.ReadOnlyTransaction, reader.delete(c, "new"));
}

fn caseKeyOrder(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    // Unsigned lexicographic order: shorter prefix first, 0x00 sorts low,
    // 0xff sorts above every ASCII byte.
    const sorted = [_][]const u8{ "\x00", "\x00\x00", "a", "a\x00", "ab", "b", "\x7f", "\x80", "\xff", "\xff\xff" };
    var shuffled = sorted;
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().shuffle([]const u8, &shuffled);
    try putAll(store, c, &shuffled);
    const reader = try store.beginRead();
    defer reader.abort();
    try expectKeys(reader, c, &sorted);
}

fn caseLimits(store: api.Store) anyerror!void {
    const limits = store.limits();
    try testing.expectEqualDeep(boundary_limits, limits);
    const txn = try store.beginWrite();
    errdefer txn.abort();

    const longest_name: [boundary_limits.max_name_len]u8 = @splat('n');
    const name_too_long: [boundary_limits.max_name_len + 1]u8 = @splat('n');
    _ = try txn.createCollection(&longest_name);
    try testing.expectError(error.InvalidName, txn.createCollection(&name_too_long));
    const c = try txn.openCollection(&longest_name);

    const longest_key: [boundary_limits.max_key_len]u8 = @splat('k');
    const key_too_long: [boundary_limits.max_key_len + 1]u8 = @splat('k');
    const longest_value: [boundary_limits.max_value_len]u8 = @splat('v');
    const value_too_long: [boundary_limits.max_value_len + 1]u8 = @splat('v');
    try txn.put(c, &longest_key, &longest_value, .insert);
    try expectValue(txn, c, &longest_key, &longest_value);
    try testing.expectError(error.KeyTooLarge, txn.put(c, &key_too_long, "v", .upsert));
    try testing.expectError(error.ValueTooLarge, txn.put(c, "k", &value_too_long, .upsert));
    try testing.expectError(error.EmptyKey, txn.put(c, "", "v", .upsert));
    try testing.expectError(error.EmptyKey, txn.get(c, ""));
    try testing.expectError(error.EmptyKey, txn.delete(c, ""));
    try txn.commit();
}

fn caseIsolation(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    try putAll(store, c, &.{"old"});

    const before = try store.beginRead();
    defer before.abort();

    const writer = try store.beginWrite();
    try testing.expectError(error.WriterBusy, store.beginWrite());
    try writer.put(c, "new", "new", .insert);
    try testing.expect(try writer.delete(c, "old"));
    // The writer sees its own changes; readers do not.
    try expectValue(writer, c, "new", "new");
    try expectValue(writer, c, "old", null);
    try expectValue(before, c, "new", null);
    try expectValue(before, c, "old", "old");

    // A reader that starts while the writer is open sees the last commit.
    const during = try store.beginRead();
    try expectValue(during, c, "new", null);
    try writer.commit();
    try expectValue(during, c, "new", null);
    try expectValue(during, c, "old", "old");
    try during.commit();

    const after = try store.beginRead();
    defer after.abort();
    try expectValue(after, c, "new", "new");
    try expectValue(after, c, "old", null);
    // The first reader still sees its snapshot.
    try expectValue(before, c, "old", "old");

    // Abort discards everything.
    const discarded = try store.beginWrite();
    try discarded.put(c, "gone", "gone", .insert);
    discarded.abort();
    const last = try store.beginRead();
    defer last.abort();
    try expectValue(last, c, "gone", null);
}

fn caseCursorEmpty(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    const reader = try store.beginRead();
    defer reader.abort();
    const cursor = try reader.openCursor(c);
    defer cursor.close();
    try testing.expect(!try cursor.next());
    try testing.expect(!try cursor.prev());
    try testing.expect(!try cursor.first());
    try testing.expect(!try cursor.last());
    try testing.expect(!try cursor.seek("a", .at_least));
    try testing.expect(!try cursor.seek("a", .exact));
}

fn caseCursorMoves(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    try putAll(store, c, &.{ "b", "d", "f" });
    const reader = try store.beginRead();
    defer reader.abort();
    const cursor = try reader.openCursor(c);
    defer cursor.close();

    // A new cursor is before the first entry.
    try expectCursorAt(cursor, try cursor.prev(), null);
    try expectCursorAt(cursor, try cursor.next(), "b");
    try testing.expectEqualSlices(u8, "b", cursor.value());
    try expectCursorAt(cursor, try cursor.next(), "d");
    try expectCursorAt(cursor, try cursor.next(), "f");
    // Past the end: stays after the last; prev comes back to the last.
    try expectCursorAt(cursor, try cursor.next(), null);
    try expectCursorAt(cursor, try cursor.next(), null);
    try expectCursorAt(cursor, try cursor.prev(), "f");
    try expectCursorAt(cursor, try cursor.prev(), "d");
    try expectCursorAt(cursor, try cursor.prev(), "b");
    // Before the first: stays; next comes back to the first.
    try expectCursorAt(cursor, try cursor.prev(), null);
    try expectCursorAt(cursor, try cursor.prev(), null);
    try expectCursorAt(cursor, try cursor.next(), "b");

    try expectCursorAt(cursor, try cursor.last(), "f");
    try expectCursorAt(cursor, try cursor.first(), "b");

    try expectCursorAt(cursor, try cursor.seek("d", .exact), "d");
    try expectCursorAt(cursor, try cursor.seek("d", .at_least), "d");
    try expectCursorAt(cursor, try cursor.seek("c", .at_least), "d");
    try expectCursorAt(cursor, try cursor.seek("a", .at_least), "b");
    // A failed exact seek leaves the cursor after the last entry.
    try expectCursorAt(cursor, try cursor.seek("c", .exact), null);
    try expectCursorAt(cursor, try cursor.prev(), "f");
    try expectCursorAt(cursor, try cursor.seek("g", .at_least), null);
    try expectCursorAt(cursor, try cursor.prev(), "f");
}

fn caseCursorStableAcrossWrites(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    try putAll(store, c, &.{ "b", "d", "f", "h" });
    const txn = try store.beginWrite();
    errdefer txn.abort();
    try walkWhileWriting(txn, c);
    // Cursors are closed before their transaction ends.
    try txn.commit();
}

fn walkWhileWriting(txn: api.Transaction, c: api.Collection) !void {
    const cursor = try txn.openCursor(c);
    defer cursor.close();

    // Delete the current entry: next continues after it.
    try expectCursorAt(cursor, try cursor.seek("d", .exact), "d");
    try testing.expect(try txn.delete(c, "d"));
    try expectCursorAt(cursor, try cursor.next(), "f");

    // Insert ahead of the cursor: seen. Insert behind: not revisited.
    try txn.put(c, "g", "g", .insert);
    try txn.put(c, "a", "a", .insert);
    try expectCursorAt(cursor, try cursor.next(), "g");
    try expectCursorAt(cursor, try cursor.next(), "h");

    // Delete the next entry: it is skipped.
    try expectCursorAt(cursor, try cursor.seek("b", .exact), "b");
    try testing.expect(try txn.delete(c, "f"));
    try expectCursorAt(cursor, try cursor.next(), "g");

    // prev after deleting the current entry goes to the largest smaller key.
    try testing.expect(try txn.delete(c, "g"));
    try expectCursorAt(cursor, try cursor.prev(), "b");

    // Updating the current entry's value keeps the position.
    try txn.put(c, "b", "B", .update);
    try expectCursorAt(cursor, try cursor.next(), "h");
    try expectCursorAt(cursor, try cursor.prev(), "b");
    try testing.expectEqualSlices(u8, "B", cursor.value());

    // prev sees an entry inserted just behind the cursor.
    try expectCursorAt(cursor, try cursor.seek("h", .exact), "h");
    try txn.put(c, "c", "c", .insert);
    try expectCursorAt(cursor, try cursor.prev(), "c");
    try expectCursorAt(cursor, try cursor.next(), "h");

    // Drain the collection while iterating.
    try expectCursorAt(cursor, try cursor.first(), "a");
    while (true) {
        const key = try testing.allocator.dupe(u8, cursor.key());
        defer testing.allocator.free(key);
        try testing.expect(try txn.delete(c, key));
        if (!try cursor.next()) break;
    }
    try testing.expect(!try cursor.first());
}

fn caseCursorSnapshot(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    try putAll(store, c, &.{ "a", "c" });
    const reader = try store.beginRead();
    defer reader.abort();
    const cursor = try reader.openCursor(c);
    defer cursor.close();
    try expectCursorAt(cursor, try cursor.first(), "a");

    const writer = try store.beginWrite();
    try writer.put(c, "b", "b", .insert);
    try testing.expect(try writer.delete(c, "c"));
    try writer.commit();

    // The reader's cursor still walks its snapshot.
    try expectCursorAt(cursor, try cursor.next(), "c");
    try expectCursorAt(cursor, try cursor.next(), null);
}

fn caseRanges(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    try putAll(store, c, &.{ "b", "d", "f", "h" });
    const reader = try store.beginRead();
    defer reader.abort();

    const RangeCase = struct {
        lower: ?api.Bound,
        upper: ?api.Bound,
        forward: []const []const u8,
    };
    const inc = struct {
        fn f(key: []const u8) api.Bound {
            return .{ .key = key, .inclusive = true };
        }
    }.f;
    const exc = struct {
        fn f(key: []const u8) api.Bound {
            return .{ .key = key, .inclusive = false };
        }
    }.f;
    const range_cases = [_]RangeCase{
        .{ .lower = null, .upper = null, .forward = &.{ "b", "d", "f", "h" } },
        .{ .lower = inc("d"), .upper = inc("f"), .forward = &.{ "d", "f" } },
        .{ .lower = exc("d"), .upper = inc("f"), .forward = &.{"f"} },
        .{ .lower = inc("d"), .upper = exc("f"), .forward = &.{"d"} },
        .{ .lower = exc("d"), .upper = exc("f"), .forward = &.{} },
        .{ .lower = inc("c"), .upper = inc("g"), .forward = &.{ "d", "f" } },
        .{ .lower = exc("c"), .upper = exc("g"), .forward = &.{ "d", "f" } },
        .{ .lower = inc("a"), .upper = null, .forward = &.{ "b", "d", "f", "h" } },
        .{ .lower = null, .upper = exc("b"), .forward = &.{} },
        .{ .lower = inc("i"), .upper = null, .forward = &.{} },
        .{ .lower = null, .upper = inc("z"), .forward = &.{ "b", "d", "f", "h" } },
        .{ .lower = inc("f"), .upper = inc("d"), .forward = &.{} },
        .{ .lower = exc("h"), .upper = null, .forward = &.{} },
    };
    for (range_cases) |case| {
        inline for (.{ api.Direction.forward, api.Direction.backward }) |direction| {
            const cursor = try reader.openCursor(c);
            defer cursor.close();
            var range = api.Range.init(cursor, case.lower, case.upper, direction);
            var got: std.ArrayList([]const u8) = .empty;
            defer got.deinit(testing.allocator);
            while (try range.next()) |entry| try got.append(testing.allocator, entry.key);
            try testing.expectEqual(case.forward.len, got.items.len);
            for (case.forward, 0..) |want, i| {
                const index = if (direction == .forward) i else case.forward.len - 1 - i;
                try testing.expectEqualSlices(u8, want, got.items[index]);
            }
            // An exhausted range stays exhausted.
            try testing.expect(try range.next() == null);
        }
    }
}

fn caseStats(store: api.Store) anyerror!void {
    const c = try setupCollection(store, "c");
    const txn = try store.beginWrite();
    errdefer txn.abort();
    try testing.expectEqualDeep(api.Stats{ .entries = 0, .key_bytes = 0, .value_bytes = 0 }, try txn.stats(c));
    try txn.put(c, "ab", "xyz", .insert);
    try txn.put(c, "c", "", .insert);
    try testing.expectEqualDeep(api.Stats{ .entries = 2, .key_bytes = 3, .value_bytes = 3 }, try txn.stats(c));
    try testing.expect(try txn.delete(c, "ab"));
    try testing.expectEqualDeep(api.Stats{ .entries = 1, .key_bytes = 1, .value_bytes = 0 }, try txn.stats(c));
    try txn.commit();
}

/// Random operations on two collections against a sorted-map model, with
/// commits, aborts, snapshot readers and seeks.
fn caseRandomAgainstModel(store: api.Store) anyerror!void {
    const allocator = testing.allocator;
    const seed = 0x5eed;
    const rounds = 60;
    const max_ops = 25;
    const key_space = 40;
    const collection_count = 2;

    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    const Model = std.StringArrayHashMapUnmanaged([]const u8);
    var committed: [collection_count]Model = @splat(.empty);
    var working: [collection_count]Model = @splat(.empty);
    defer for (&committed, &working) |*a, *b| {
        a.deinit(allocator);
        b.deinit(allocator);
    };
    // Keys and values are drawn from fixed tables so the model can hold
    // slices without owning them.
    var key_table: [key_space][4]u8 = undefined;
    for (&key_table, 0..) |*key, i| _ = std.fmt.bufPrint(key, "k{d:0>3}", .{i}) catch unreachable;
    const value_table = [_][]const u8{ "", "v1", "value-two", "a somewhat longer value" };

    var collections: [collection_count]api.Collection = undefined;
    {
        const txn = try store.beginWrite();
        errdefer txn.abort();
        for (&collections, 0..) |*collection, i| {
            var name: [2]u8 = .{ 'c', '0' + @as(u8, @intCast(i)) };
            collection.* = try txn.createCollection(&name);
        }
        try txn.commit();
    }

    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        // A reader on the committed state, checked again after the writer
        // has committed or aborted: it must still see the same state.
        const reader = try store.beginRead();
        defer reader.abort();
        var before: [collection_count]Model = undefined;
        for (&before, &committed) |*b, *c| b.* = try c.clone(allocator);
        defer for (&before) |*b| b.deinit(allocator);

        const txn = try store.beginWrite();
        var txn_open = true;
        errdefer if (txn_open) txn.abort();
        for (&working, &committed) |*w, *c| {
            w.deinit(allocator);
            w.* = try c.clone(allocator);
        }
        const ops = random.uintAtMost(u32, max_ops);
        var op: u32 = 0;
        while (op < ops) : (op += 1) {
            const which = random.uintLessThan(usize, collection_count);
            const key: []const u8 = &key_table[random.uintLessThan(usize, key_space)];
            const value = value_table[random.uintLessThan(usize, value_table.len)];
            const model = &working[which];
            switch (random.uintLessThan(u8, 4)) {
                0 => {
                    const result = txn.put(collections[which], key, value, .insert);
                    if (model.contains(key)) try testing.expectError(error.KeyExists, result) else {
                        try result;
                        try model.put(allocator, key, value);
                    }
                },
                1 => {
                    const result = txn.put(collections[which], key, value, .update);
                    if (model.contains(key)) {
                        try result;
                        try model.put(allocator, key, value);
                    } else try testing.expectError(error.KeyNotFound, result);
                },
                2 => {
                    try txn.put(collections[which], key, value, .upsert);
                    try model.put(allocator, key, value);
                },
                else => try testing.expectEqual(model.orderedRemove(key), try txn.delete(collections[which], key)),
            }
        }
        for (collections, &working) |collection, *model| try expectMatchesModel(txn, collection, model);

        if (random.uintLessThan(u8, 4) == 0) {
            txn.abort();
        } else {
            try txn.commit();
            for (&committed, &working) |*c, *w| {
                c.deinit(allocator);
                c.* = try w.clone(allocator);
            }
        }
        txn_open = false;
        for (collections, &before) |collection, *model| try expectMatchesModel(reader, collection, model);
        const fresh = try store.beginRead();
        defer fresh.abort();
        for (collections, &committed) |collection, *model| try expectMatchesModel(fresh, collection, model);
    }
}

fn expectMatchesModel(txn: api.Transaction, collection: api.Collection, model: anytype) !void {
    const allocator = testing.allocator;
    // Sorted copy of the model's keys.
    const keys = try allocator.dupe([]const u8, model.keys());
    defer allocator.free(keys);
    std.mem.sort([]const u8, keys, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    try expectKeys(txn, collection, keys);
    for (keys) |key| try expectValue(txn, collection, key, model.get(key).?);
    const stats = try txn.stats(collection);
    try testing.expectEqual(@as(u64, keys.len), stats.entries);
    // Seeks agree with the model at every key and between keys.
    const cursor = try txn.openCursor(collection);
    defer cursor.close();
    for (keys, 0..) |key, i| {
        try expectCursorAt(cursor, try cursor.seek(key, .exact), key);
        try expectCursorAt(cursor, try cursor.prev(), if (i == 0) null else keys[i - 1]);
    }
}
