//! Conformance suite: the same tests run against every compiled-in engine.

const std = @import("std");
const api = @import("api.zig");
const testing = std.testing;

const engines: []const api.EngineKind = if (api.lmdb_enabled) &.{ .lmdb, .zid } else &.{.zid};

const tmp_prefix = ".zig-cache/tmp/";
const db_name = "/db";
const max_test_path = 256;
const test_map_size: usize = 256 << 20;
const small_cache_pages: u32 = 64;
const model_keys: usize = 20000;
const model_seed: u64 = 0x5EED;
const key_len = 16;
const word = 8;

const Fixture = struct {
    tmp: testing.TmpDir,
    path_buf: [max_test_path]u8 = undefined,
    path_len: usize = 0,
    engine: api.EngineKind,
    mmap_reads: bool = true,
    autocheckpoint_frames: u32 = api.default_autocheckpoint_frames,

    fn init(engine: api.EngineKind) Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .engine = engine };
        const written = std.fmt.bufPrint(&f.path_buf, tmp_prefix ++ "{s}" ++ db_name ++ "\x00", .{&f.tmp.sub_path}) catch unreachable;
        f.path_len = written.len - 1;
        return f;
    }
    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }
    fn open(self: *Fixture) !api.Store {
        return api.Store.open(.{
            .allocator = testing.allocator,
            .io = testing.io,
            .path = self.path_buf[0..self.path_len :0],
            .engine = self.engine,
            .durability = .normal,
            .map_size = test_map_size,
            .cache_pages = small_cache_pages,
            .mmap_reads = self.mmap_reads,
            .autocheckpoint_frames = self.autocheckpoint_frames,
        });
    }
};

fn makeKey(i: u64, out: *[key_len]u8) []const u8 {
    std.mem.writeInt(u64, out[0..word], std.hash.int(i), .big);
    std.mem.writeInt(u64, out[word..][0..word], i, .big);
    return out;
}

fn valueFor(i: u64, out: []u8) []const u8 {
    const len = 1 + (i % (out.len - 1));
    for (out[0..len], 0..) |*b, j| b.* = @truncate(i +% j);
    return out[0..len];
}

test "empty store, basic put/get/overwrite/delete" {
    for (engines) |engine| {
        var f = Fixture.init(engine);
        defer f.deinit();
        const store = try f.open();
        defer store.close();

        var txn = try store.begin(.write);
        try testing.expectEqual(null, try txn.get("missing"));
        var c = try txn.cursor();
        try testing.expectEqual(null, try c.first());
        c.close();
        try txn.put("k1", "one");
        try txn.put("k2", "two");
        try testing.expectEqualStrings("one", (try txn.get("k1")).?);
        try txn.put("k1", "uno");
        try testing.expectEqualStrings("uno", (try txn.get("k1")).?);
        try txn.put("k1", "a longer value");
        try testing.expectEqualStrings("a longer value", (try txn.get("k1")).?);
        try testing.expect(try txn.delete("k2"));
        try testing.expect(!try txn.delete("k2"));
        try testing.expectEqual(null, try txn.get("k2"));
        try testing.expectError(error.InvalidKey, txn.put("", "x"));
        try txn.commit();

        var r = try store.begin(.read);
        try testing.expectError(error.ReadOnly, r.put("k3", "x"));
        try testing.expectEqualStrings("a longer value", (try r.get("k1")).?);
        const rc = try r.cursor();
        try testing.expectError(error.CursorsOpen, r.commit());
        rc.close();
        try r.commit();
    }
}

test "abort discards, commit survives reopen" {
    for (engines) |engine| {
        var f = Fixture.init(engine);
        defer f.deinit();
        {
            const store = try f.open();
            defer store.close();
            var txn = try store.begin(.write);
            try txn.put("kept", "1");
            try txn.commit();
            txn = try store.begin(.write);
            try txn.put("dropped", "2");
            txn.abort();
            txn = try store.begin(.read);
            try testing.expectEqual(null, try txn.get("dropped"));
            txn.abort();
        }
        const store = try f.open();
        defer store.close();
        var txn = try store.begin(.read);
        defer txn.abort();
        try testing.expectEqualStrings("1", (try txn.get("kept")).?);
        try testing.expectEqual(null, try txn.get("dropped"));
    }
}

fn lessThan(_: void, a: [key_len]u8, b: [key_len]u8) bool {
    return std.mem.order(u8, &a, &b) == .lt;
}

test "model check: random inserts, deletes, scans, seeks and ranges" {
    for (engines) |engine| try modelCheck(engine, true);
    // ZID with read transactions going through the page cache instead of
    // the memory map.
    try modelCheck(.zid, false);
}

fn modelCheck(engine: api.EngineKind, mmap_reads: bool) !void {
    {
        var f = Fixture.init(engine);
        f.mmap_reads = mmap_reads;
        defer f.deinit();
        const store = try f.open();
        defer store.close();

        var keys = try testing.allocator.alloc([key_len]u8, model_keys);
        defer testing.allocator.free(keys);
        var vbuf: [200]u8 = undefined;
        const batch = model_keys / 4;
        var i: u64 = 0;
        while (i < model_keys) {
            var txn = try store.begin(.write);
            const end = @min(i + batch, model_keys);
            while (i < end) : (i += 1) {
                _ = makeKey(i, &keys[i]);
                try txn.put(&keys[i], valueFor(i, &vbuf));
            }
            try txn.commit();
        }
        // Delete every third key.
        {
            var txn = try store.begin(.write);
            var d: u64 = 0;
            while (d < model_keys) : (d += 3) try testing.expect(try txn.delete(&keys[d]));
            try txn.commit();
        }
        var live = std.ArrayList([key_len]u8).empty;
        defer live.deinit(testing.allocator);
        for (keys, 0..) |k, idx| if (idx % 3 != 0) try live.append(testing.allocator, k);
        std.mem.sort([key_len]u8, live.items, {}, lessThan);

        var txn = try store.begin(.read);
        defer txn.abort();
        // Point reads.
        for (keys, 0..) |k, idx| {
            const got = try txn.get(&k);
            if (idx % 3 == 0) {
                try testing.expectEqual(null, got);
            } else {
                try testing.expectEqualSlices(u8, valueFor(idx, &vbuf), got.?);
            }
        }
        // Forward and backward scans.
        var c = try txn.cursor();
        defer c.close();
        var n: usize = 0;
        var e = try c.first();
        while (e) |entry| : (e = try c.next()) {
            try testing.expectEqualSlices(u8, &live.items[n], entry.key);
            n += 1;
        }
        try testing.expectEqual(live.items.len, n);
        e = try c.last();
        while (e) |entry| : (e = try c.prev()) {
            n -= 1;
            try testing.expectEqualSlices(u8, &live.items[n], entry.key);
        }
        try testing.expectEqual(0, n);
        // Seeks to deleted keys land on the next live key.
        var prng = std.Random.DefaultPrng.init(model_seed);
        const random = prng.random();
        for (0..1000) |_| {
            const idx = random.uintLessThan(usize, model_keys);
            const target = &keys[idx];
            const pos = std.sort.lowerBound([key_len]u8, live.items, target.*, struct {
                fn cmp(ctx: [key_len]u8, item: [key_len]u8) std.math.Order {
                    return std.mem.order(u8, &ctx, &item);
                }
            }.cmp);
            const got = try c.seek(target);
            if (pos == live.items.len) {
                try testing.expectEqual(null, got);
            } else {
                try testing.expectEqualSlices(u8, &live.items[pos], got.?.key);
                if (pos > 0) try testing.expectEqualSlices(u8, &live.items[pos - 1], (try c.prev()).?.key);
            }
        }
        // Half-open range.
        const lo = live.items[100];
        const hi = live.items[200];
        var range: api.Range = .{ .cursor = c, .start = &lo, .end = &hi };
        var count: usize = 0;
        while (try range.next()) |entry| : (count += 1) try testing.expectEqualSlices(u8, &live.items[100 + count], entry.key);
        try testing.expectEqual(100, count);
        try testing.expectEqual(@as(u64, live.items.len), try txn.checkIntegrity(testing.allocator));
    }
}

test "cursor keeps its place across writes in the same transaction" {
    for (engines) |engine| {
        var f = Fixture.init(engine);
        defer f.deinit();
        const store = try f.open();
        defer store.close();
        var txn = try store.begin(.write);
        try txn.put("b", "2");
        try txn.put("d", "4");
        try txn.put("f", "6");
        var c = try txn.cursor();
        try testing.expectEqualStrings("b", (try c.first()).?.key);
        try txn.put("a", "1");
        try txn.put("c", "3");
        try testing.expectEqualStrings("c", (try c.next()).?.key);
        try testing.expectEqualStrings("d", (try c.next()).?.key);
        c.close();
        try txn.commit();
    }
}

// --- Edge cases (ported from the m1/storage-api conformance suite) --------

/// Opens a fresh store for `engine`, runs `body` on it, and cleans up.
fn withStore(engine: api.EngineKind, body: *const fn (store: api.Store) anyerror!void) !void {
    var f = Fixture.init(engine);
    defer f.deinit();
    const store = try f.open();
    defer store.close();
    body(store) catch |err| {
        std.debug.print("conformance edge case failed on engine {t}: {t}\n", .{ engine, err });
        return err;
    };
}

fn putAll(store: api.Store, keys: []const []const u8) !void {
    var txn = try store.begin(.write);
    errdefer txn.abort();
    for (keys) |key| try txn.put(key, key);
    try txn.commit();
}

fn expectKey(expected: ?[]const u8, entry: ?api.Entry) !void {
    if (expected) |key| {
        try testing.expect(entry != null);
        try testing.expectEqualSlices(u8, key, entry.?.key);
    } else {
        try testing.expectEqual(null, entry);
    }
}

test "keys are ordered by unsigned bytes" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            // Shorter prefix first, 0x00 sorts low, 0x80 and above sort
            // above every ASCII byte.
            const sorted = [_][]const u8{ "\x00", "\x00\x00", "a", "a\x00", "ab", "b", "\x7f", "\x80", "\xff", "\xff\xff" };
            var shuffled = sorted;
            var prng = std.Random.DefaultPrng.init(model_seed);
            prng.random().shuffle([]const u8, &shuffled);
            try putAll(store, &shuffled);

            var txn = try store.begin(.read);
            defer txn.abort();
            const c = try txn.cursor();
            defer c.close();
            var e = try c.first();
            for (sorted) |key| {
                try expectKey(key, e);
                e = try c.next();
            }
            try testing.expectEqual(null, e);
            e = try c.last();
            var i = sorted.len;
            while (i > 0) {
                i -= 1;
                try expectKey(sorted[i], e);
                e = try c.prev();
            }
            try testing.expectEqual(null, e);
        }
    }.run);
}

test "empty values are stored and differ from absent keys" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            var txn = try store.begin(.write);
            try txn.put("empty", "");
            try testing.expectEqualStrings("", (try txn.get("empty")).?);
            try txn.commit();
            txn = try store.begin(.read);
            defer txn.abort();
            try testing.expectEqualStrings("", (try txn.get("empty")).?);
            try testing.expectEqual(null, try txn.get("absent"));
        }
    }.run);
}

test "key length limits apply to every operation" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            const longest: [api.max_key_len]u8 = @splat('k');
            const too_long: [api.max_key_len + 1]u8 = @splat('k');
            var txn = try store.begin(.write);
            defer txn.abort();
            try txn.put(&longest, "v");
            try testing.expectEqualStrings("v", (try txn.get(&longest)).?);
            try testing.expectError(error.InvalidKey, txn.put(&too_long, "v"));
            try testing.expectError(error.InvalidKey, txn.get(&too_long));
            try testing.expectError(error.InvalidKey, txn.delete(&too_long));
            try testing.expectError(error.InvalidKey, txn.get(""));
            try testing.expectError(error.InvalidKey, txn.delete(""));
            const c = try txn.cursor();
            defer c.close();
            try testing.expectError(error.InvalidKey, c.seek(&too_long));
            try testing.expectError(error.InvalidKey, c.seek(""));
            try expectKey(&longest, try c.seek(&longest));
        }
    }.run);
}

test "cursor on an empty store finds nothing" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            var txn = try store.begin(.read);
            defer txn.abort();
            const c = try txn.cursor();
            defer c.close();
            try testing.expectEqual(null, try c.next());
            try testing.expectEqual(null, try c.prev());
            try testing.expectEqual(null, try c.first());
            try testing.expectEqual(null, try c.last());
            try testing.expectEqual(null, try c.seek("a"));
        }
    }.run);
}

test "cursor moves and seeks" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            try putAll(store, &.{ "b", "d", "f" });
            var txn = try store.begin(.read);
            defer txn.abort();
            {
                // A fresh cursor: next acts like first.
                const c = try txn.cursor();
                defer c.close();
                try expectKey("b", try c.next());
                try expectKey("d", try c.next());
            }
            {
                // A fresh cursor: prev acts like last.
                const c = try txn.cursor();
                defer c.close();
                try expectKey("f", try c.prev());
                try expectKey("d", try c.prev());
            }
            const c = try txn.cursor();
            defer c.close();
            try expectKey("b", try c.first());
            try testing.expectEqualStrings("b", (try c.first()).?.value);
            try expectKey("d", try c.next());
            try expectKey("f", try c.next());
            try expectKey(null, try c.next());
            try expectKey("f", try c.last());
            try expectKey("d", try c.prev());
            try expectKey("b", try c.prev());
            try expectKey(null, try c.prev());
            // Seeks hit a key, land between keys, or run past the end.
            try expectKey("d", try c.seek("d"));
            try expectKey("d", try c.seek("c"));
            try expectKey("b", try c.seek("a"));
            try expectKey("b", try c.seek("\x00"));
            try expectKey(null, try c.seek("g"));
            // After a successful seek the cursor moves both ways.
            try expectKey("d", try c.seek("c"));
            try expectKey("b", try c.prev());
            try expectKey("d", try c.seek("d"));
            try expectKey("f", try c.next());
        }
    }.run);
}

test "cursor continues correctly after deletes in the same transaction" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            try putAll(store, &.{ "b", "d", "f", "h" });
            var txn = try store.begin(.write);
            errdefer txn.abort();
            {
                const c = try txn.cursor();
                defer c.close();
                // Delete the entry after the cursor: it is skipped.
                try expectKey("b", try c.seek("b"));
                try testing.expect(try txn.delete("d"));
                try expectKey("f", try c.next());
                try expectKey("h", try c.next());
                try expectKey(null, try c.next());
            }
            {
                // Drain the store while iterating, reseeking after each
                // delete (the contract leaves the position after deleting
                // the current entry to the engine).
                const c = try txn.cursor();
                defer c.close();
                var e = try c.first();
                var deleted: usize = 0;
                while (e) |entry| : (deleted += 1) {
                    var buf: [api.max_key_len]u8 = undefined;
                    const key = buf[0..entry.key.len];
                    @memcpy(key, entry.key);
                    try testing.expect(try txn.delete(key));
                    e = try c.first();
                }
                try testing.expectEqual(3, deleted);
                try testing.expectEqual(null, try c.last());
            }
            try txn.commit();
        }
    }.run);
}

test "ranges are half-open and handle every bound shape" {
    for (engines) |engine| try withStore(engine, struct {
        fn run(store: api.Store) !void {
            try putAll(store, &.{ "b", "d", "f", "h" });
            var txn = try store.begin(.read);
            defer txn.abort();
            const Case = struct { start: ?[]const u8, end: ?[]const u8, keys: []const []const u8 };
            const cases = [_]Case{
                .{ .start = null, .end = null, .keys = &.{ "b", "d", "f", "h" } },
                .{ .start = "d", .end = "f", .keys = &.{"d"} },
                .{ .start = "d", .end = "g", .keys = &.{ "d", "f" } },
                .{ .start = "c", .end = "h", .keys = &.{ "d", "f" } },
                .{ .start = "a", .end = null, .keys = &.{ "b", "d", "f", "h" } },
                .{ .start = null, .end = "b", .keys = &.{} },
                .{ .start = null, .end = "c", .keys = &.{"b"} },
                .{ .start = "i", .end = null, .keys = &.{} },
                .{ .start = "h", .end = null, .keys = &.{"h"} },
                .{ .start = "f", .end = "d", .keys = &.{} },
                .{ .start = "d", .end = "d", .keys = &.{} },
                .{ .start = null, .end = "z", .keys = &.{ "b", "d", "f", "h" } },
            };
            for (cases) |case| {
                const c = try txn.cursor();
                defer c.close();
                var range: api.Range = .{ .cursor = c, .start = case.start, .end = case.end };
                for (case.keys) |key| try expectKey(key, try range.next());
                try testing.expectEqual(null, try range.next());
            }
        }
    }.run);
}

test "readers keep their snapshot while a writer changes, commits and aborts" {
    for (engines) |engine| {
        try withStore(engine, struct {
            fn run(store: api.Store) !void {
                try putAll(store, &.{ "a", "b", "c" });
                const before = try store.begin(.read);
                const place = try before.cursor();
                try expectKey("a", try place.first());

                const writer = try store.begin(.write);
                try testing.expectError(error.TransactionActive, store.begin(.write));
                try writer.put("a", "changed");
                try writer.put("bb", "new");
                try testing.expect(try writer.delete("c"));

                // A reader that starts now sees the last commit, not the open transaction.
                const during = try store.begin(.read);
                try testing.expectEqual(null, try during.get("bb"));
                try writer.commit();
                const after = try store.begin(.read);

                try expectKey("b", try place.next());
                try expectKey("c", try place.next());
                try expectKey(null, try place.next());
                place.close();
                for ([_]api.Txn{ before, during }) |old| {
                    try testing.expectEqualStrings("a", (try old.get("a")).?);
                    try testing.expectEqual(null, try old.get("bb"));
                    try testing.expectEqualStrings("c", (try old.get("c")).?);
                }
                try testing.expectEqualStrings("changed", (try after.get("a")).?);
                try testing.expectEqualStrings("new", (try after.get("bb")).?);
                try testing.expectEqual(null, try after.get("c"));

                const undone = try store.begin(.write);
                try undone.put("a", "undone");
                undone.abort();
                try testing.expectEqualStrings("changed", (try after.get("a")).?);
                before.abort();
                try during.commit();
                after.abort();
            }
        }.run);
    }
}

const snapshot_keys: u64 = 400;
const snapshot_rounds: u64 = 60;
const snapshot_readers = 5;

/// The value of every key in round `round` starts with the round, so a page of another commit shows.
fn roundValue(round: u64, i: u64, out: []u8) []const u8 {
    std.mem.writeInt(u64, out[0..word], round, .little);
    return out[0 .. word + (round * 7 + i) % (out.len - word)];
}

fn expectRound(txn: api.Txn, round: u64) !void {
    var key_buf: [key_len]u8 = undefined;
    var value_buf: [max_round_value]u8 = @splat(0xa5);
    for (0..snapshot_keys) |i| {
        const got = try txn.get(makeKey(i, &key_buf));
        // Each round leaves out another eleventh of the keys.
        if ((i + round) % 11 == 0) {
            try testing.expectEqual(null, got);
        } else {
            try testing.expectEqualSlices(u8, roundValue(round, i, &value_buf), got.?);
        }
    }
    const c = try txn.cursor();
    defer c.close();
    var n: u64 = 0;
    while (try c.next()) |entry| : (n += 1) try testing.expectEqual(round, std.mem.readInt(u64, entry.value[0..word], .little));
    var expected: u64 = 0;
    for (0..snapshot_keys) |i| expected += @intFromBool((i + round) % 11 != 0);
    try testing.expectEqual(expected, n);
    try testing.expectEqual(expected, try txn.checkIntegrity(testing.allocator));
}

const max_round_value = 90;

fn snapshotRounds(engine: api.EngineKind, mmap_reads: bool) !void {
    var f = Fixture.init(engine);
    f.mmap_reads = mmap_reads;
    f.autocheckpoint_frames = 50;
    defer f.deinit();
    const store = try f.open();
    defer store.close();
    var readers: [snapshot_readers]?struct { txn: api.Txn, round: u64 } = @splat(null);
    var key_buf: [key_len]u8 = undefined;
    var value_buf: [max_round_value]u8 = @splat(0xa5);
    for (0..snapshot_rounds) |round| {
        const writer = try store.begin(.write);
        for (0..snapshot_keys) |i| {
            const key = makeKey(i, &key_buf);
            if ((i + round) % 11 == 0) _ = try writer.delete(key) else try writer.put(key, roundValue(round, i, &value_buf));
        }
        // Readers of older rounds read while the writer has changes of its own.
        if (readers[round % snapshot_readers]) |r| try expectRound(r.txn, r.round);
        try writer.commit();
        for (readers) |reader| {
            if (reader) |r| try expectRound(r.txn, r.round);
        }
        // Every twelfth round closes all readers, so checkpoints run between the snapshots too.
        for (&readers, 0..) |*reader, i| {
            if (i != round % snapshot_readers and round % 12 != 0) continue;
            if (reader.*) |r| r.txn.abort();
            reader.* = null;
        }
        if (round % 12 != 0) readers[round % snapshot_readers] = .{ .txn = try store.begin(.read), .round = round };
    }
    for (readers) |reader| {
        if (reader) |r| r.txn.abort();
    }
}

test "several readers of different commits stay stable across commits and checkpoints" {
    for (engines) |engine| try snapshotRounds(engine, true);
    try snapshotRounds(.zid, false);
}
