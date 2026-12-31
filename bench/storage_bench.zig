//! Storage engine benchmark: one phase per process so peak RSS is per phase.
//!
//! Usage: zite-storage-bench <lmdb|zid> <db path> <phase> <records> <value bytes> <param>
//!
//! Phases:
//!   load    insert <records> keys in random order, <param> puts per commit
//!   mixed   <param> operations, half random reads and half random
//!           overwrites, `mixed_batch` operations per commit
//!   scan    full cursor scan
//!   single  <param> commits of one new key each; reports p50/p99 latency
//!   delete  delete nine of ten loaded keys in random order, <param> deletes
//!           per commit; the driver reports the file size before and after
//!
//! Every commit uses Durability.full. Prints one JSON line. Driven by
//! bench/run_storage_bench.py.

const std = @import("std");
const builtin = @import("builtin");
const zite = @import("zite");
const storage = zite.storage;

const key_len = 16;
const word = 8;
const mixed_batch = 1000;
/// The delete phase keeps every tenth key.
const delete_keep_one_in = 10;
const ns_per_us = 1000.0;
const ns_per_s = 1e9;
const percent_p50 = 50;
const percent_p99 = 99;
const percent_all = 100;
const linux_rss_unit = 1024;
const arg_count = 7;
/// Optional eighth argument: ZID page size in bytes.
const arg_count_with_page_size = 8;
const max_value = 1 << 16;
const single_key_base: u64 = 1 << 62;

fn makeKey(i: u64, out: *[key_len]u8) []const u8 {
    std.mem.writeInt(u64, out[0..word], std.hash.int(i), .big);
    std.mem.writeInt(u64, out[word..][0..word], i, .big);
    return out;
}

fn fillValue(i: u64, out: []u8) void {
    var x = std.hash.int(i ^ 0xA5A5A5A5);
    for (out, 0..) |*b, j| {
        if (j % word == 0) x = std.hash.int(x);
        b.* = @truncate(x >> @intCast((j % word) * word));
    }
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn maxRss() u64 {
    const usage = std.posix.getrusage(0);
    const raw: u64 = @intCast(usage.maxrss);
    return if (builtin.os.tag == .linux) raw * linux_rss_unit else raw;
}

fn percentile(sorted: []const u64, pct: u64) u64 {
    if (sorted.len == 0) return 0;
    const idx = @min(sorted.len - 1, sorted.len * pct / percent_all);
    return sorted[idx];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    var argv: [arg_count_with_page_size][:0]const u8 = undefined;
    var argc: usize = 0;
    while (args.next()) |a| : (argc += 1) {
        if (argc == arg_count_with_page_size) return error.TooManyArguments;
        argv[argc] = a;
    }
    if (argc != arg_count and argc != arg_count_with_page_size) {
        std.debug.print("usage: zite-storage-bench <lmdb|zid> <path> <load|mixed|scan|single|delete> <records> <value bytes> <param>\n", .{});
        return error.InvalidArguments;
    }
    const engine = std.meta.stringToEnum(storage.EngineKind, argv[1]) orelse return error.InvalidEngine;
    const path = argv[2];
    const phase = argv[3];
    const records = try std.fmt.parseInt(u64, argv[4], 10);
    const value_len = try std.fmt.parseInt(usize, argv[5], 10);
    const param = try std.fmt.parseInt(u64, argv[6], 10);
    if (value_len > max_value) return error.ValueTooLarge;

    const page_size: u32 = if (argc == arg_count_with_page_size) try std.fmt.parseInt(u32, argv[arg_count], 10) else storage.default_page_size;
    const store = try storage.Store.open(.{ .allocator = gpa, .io = io, .path = path, .engine = engine, .durability = .full, .page_size = page_size });
    var value_buf: [max_value]u8 = undefined;
    const value = value_buf[0..value_len];
    var key: [key_len]u8 = undefined;
    var latencies: std.ArrayList(u64) = .empty;
    defer latencies.deinit(gpa);
    var ops: u64 = 0;

    const start = now(io);
    if (std.mem.eql(u8, phase, "load")) {
        var i: u64 = 0;
        while (i < records) {
            const txn = try store.begin(.write);
            const end = @min(records, i + param);
            while (i < end) : (i += 1) {
                fillValue(i, value);
                try txn.put(makeKey(i, &key), value);
            }
            try txn.commit();
        }
        ops = records;
    } else if (std.mem.eql(u8, phase, "mixed")) {
        var prng = std.Random.DefaultPrng.init(param);
        const random = prng.random();
        var done: u64 = 0;
        var sink: u64 = 0;
        while (done < param) {
            const txn = try store.begin(.write);
            const end = @min(param, done + mixed_batch);
            while (done < end) : (done += 1) {
                const i = random.uintLessThan(u64, records);
                if (random.boolean()) {
                    const got = (try txn.get(makeKey(i, &key))) orelse return error.MissingKey;
                    sink +%= got[0];
                } else {
                    fillValue(i +% done, value);
                    try txn.put(makeKey(i, &key), value);
                }
            }
            try txn.commit();
        }
        std.mem.doNotOptimizeAway(sink);
        ops = param;
    } else if (std.mem.eql(u8, phase, "scan")) {
        const txn = try store.begin(.read);
        const cursor = try txn.cursor();
        var sink: u64 = 0;
        var e = try cursor.first();
        while (e) |entry| : (e = try cursor.next()) {
            ops += 1;
            sink +%= entry.value.len;
        }
        std.mem.doNotOptimizeAway(sink);
        cursor.close();
        try txn.commit();
        if (ops != records) return error.ScanCountMismatch;
    } else if (std.mem.eql(u8, phase, "single")) {
        try latencies.ensureTotalCapacity(gpa, param);
        var i: u64 = 0;
        while (i < param) : (i += 1) {
            const t0 = now(io);
            const txn = try store.begin(.write);
            fillValue(i, value);
            try txn.put(makeKey(single_key_base + i, &key), value);
            try txn.commit();
            latencies.appendAssumeCapacity(@intCast(now(io) - t0));
        }
        ops = param;
    } else if (std.mem.eql(u8, phase, "delete")) {
        var i: u64 = 0;
        while (i < records) {
            const txn = try store.begin(.write);
            var batch: u64 = 0;
            while (i < records and batch < param) : (i += 1) {
                if (i % delete_keep_one_in == 0) continue;
                if (!try txn.delete(makeKey(i, &key))) return error.MissingKey;
                batch += 1;
            }
            try txn.commit();
            ops += batch;
        }
    } else return error.InvalidPhase;
    const elapsed: u64 = @intCast(now(io) - start);
    store.close();

    std.mem.sort(u64, latencies.items, {}, std.sort.asc(u64));
    const secs = @as(f64, @floatFromInt(elapsed)) / ns_per_s;
    std.debug.print("{{\"engine\":\"{s}\",\"phase\":\"{s}\",\"records\":{d},\"value_bytes\":{d},\"ops\":{d},\"secs\":{d:.3},\"ops_per_sec\":{d:.0},\"p50_us\":{d:.1},\"p99_us\":{d:.1},\"max_rss_bytes\":{d}}}\n", .{
        @tagName(engine),                    phase,                                                                         records,                                                                       value_len, ops, secs,
        @as(f64, @floatFromInt(ops)) / secs, @as(f64, @floatFromInt(percentile(latencies.items, percent_p50))) / ns_per_us, @as(f64, @floatFromInt(percentile(latencies.items, percent_p99))) / ns_per_us, maxRss(),
    });
}
