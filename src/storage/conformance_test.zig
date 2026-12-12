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
