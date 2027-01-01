//! LMDB Engine: the storage interface over LMDB (liblmdb 0.9.36, fetched
//! through build.zig.zon). One unnamed database per environment, opened
//! with MDB_NOSUBDIR so the store is a single file plus `<path>-lock`.

const std = @import("std");
const api = @import("api.zig");

const Env = opaque {};
const MdbTxn = opaque {};
const MdbCursor = opaque {};
const Dbi = c_uint;
const Val = extern struct { size: usize, data: ?[*]u8 };
/// MDB_stat of lmdb.h.
const Stat = extern struct {
    page_size: c_uint = 0,
    depth: c_uint = 0,
    branch_pages: usize = 0,
    leaf_pages: usize = 0,
    overflow_pages: usize = 0,
    entries: usize = 0,
};

extern "c" fn mdb_env_create(env: *?*Env) c_int;
extern "c" fn mdb_env_set_mapsize(env: *Env, size: usize) c_int;
extern "c" fn mdb_env_open(env: *Env, path: [*:0]const u8, flags: c_uint, mode: c_uint) c_int;
extern "c" fn mdb_env_close(env: *Env) void;
extern "c" fn mdb_txn_begin(env: *Env, parent: ?*MdbTxn, flags: c_uint, txn: *?*MdbTxn) c_int;
extern "c" fn mdb_txn_commit(txn: *MdbTxn) c_int;
extern "c" fn mdb_txn_abort(txn: *MdbTxn) void;
extern "c" fn mdb_dbi_open(txn: *MdbTxn, name: ?[*:0]const u8, flags: c_uint, dbi: *Dbi) c_int;
extern "c" fn mdb_stat(txn: *MdbTxn, dbi: Dbi, stat: *Stat) c_int;
extern "c" fn mdb_put(txn: *MdbTxn, dbi: Dbi, key: *Val, data: *Val, flags: c_uint) c_int;
extern "c" fn mdb_get(txn: *MdbTxn, dbi: Dbi, key: *Val, data: *Val) c_int;
extern "c" fn mdb_del(txn: *MdbTxn, dbi: Dbi, key: *Val, data: ?*Val) c_int;
extern "c" fn mdb_cursor_open(txn: *MdbTxn, dbi: Dbi, cursor: *?*MdbCursor) c_int;
extern "c" fn mdb_cursor_close(cursor: *MdbCursor) void;
extern "c" fn mdb_cursor_get(cursor: *MdbCursor, key: *Val, data: *Val, op: c_int) c_int;

// Flags and codes from lmdb.h.
const mdb_nosubdir: c_uint = 0x4000;
const mdb_nosync: c_uint = 0x10000;
const mdb_rdonly: c_uint = 0x20000;
const mdb_nometasync: c_uint = 0x40000;
const mdb_notls: c_uint = 0x200000;
const mdb_nordahead: c_uint = 0x800000;
const mdb_create: c_uint = 0x40000;
const mdb_success: c_int = 0;
const mdb_notfound: c_int = -30798;
const mdb_map_full: c_int = -30792;
const mdb_bad_valsize: c_int = -30781;
// LMDB passes system errors through as positive errno values, and their
// numbers differ per system (35 is EAGAIN on macOS and EDEADLK on Linux).
const errno_enoent = errno(.NOENT);
const errno_eagain = errno(.AGAIN);
const errno_edeadlk = errno(.DEADLK);
const file_mode: c_uint = 0o644;

const op_first: c_int = 0;
const op_last: c_int = 6;
const op_next: c_int = 8;
const op_prev: c_int = 12;
const op_set_range: c_int = 17;

fn errno(code: std.posix.E) c_int {
    return @backingInt(code);
}

fn check(rc: c_int) api.Error!void {
    return switch (rc) {
        mdb_success => {},
        mdb_map_full => error.MapFull,
        mdb_bad_valsize => error.ValueTooLarge,
        errno_enoent => error.FileNotFound,
        errno_eagain => error.DatabaseLocked,
        errno_edeadlk => error.Deadlock,
        else => error.StorageFailure,
    };
}

fn val(bytes: []const u8) Val {
    return .{ .size = bytes.len, .data = @constCast(bytes.ptr) };
}

fn slice(v: Val) []const u8 {
    const data = v.data orelse return &.{};
    return data[0..v.size];
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    env: *Env,
    dbi: Dbi,
    writer: bool = false,
    readers: u32 = 0,

    pub fn open(config: api.Config) api.Error!*Store {
        if (!config.create) {
            std.Io.Dir.cwd().access(config.io, config.path, .{}) catch return error.FileNotFound;
        }
        var env_opt: ?*Env = null;
        try check(mdb_env_create(&env_opt));
        const env = env_opt orelse return error.StorageFailure;
        errdefer mdb_env_close(env);
        try check(mdb_env_set_mapsize(env, config.map_size));
        const sync_flags: c_uint = switch (config.durability) {
            .full => 0,
            .normal => mdb_nometasync,
            .off => mdb_nosync,
        };
        try check(mdb_env_open(env, config.path.ptr, mdb_nosubdir | mdb_notls | mdb_nordahead | sync_flags, file_mode));

        var txn_opt: ?*MdbTxn = null;
        try check(mdb_txn_begin(env, null, 0, &txn_opt));
        const txn = txn_opt orelse return error.StorageFailure;
        var dbi: Dbi = 0;
        check(mdb_dbi_open(txn, null, mdb_create, &dbi)) catch |err| {
            mdb_txn_abort(txn);
            return err;
        };
        try check(mdb_txn_commit(txn));

        const self = try config.allocator.create(Store);
        self.* = .{ .allocator = config.allocator, .env = env, .dbi = dbi };
        return self;
    }

    pub fn close(self: *Store) void {
        std.debug.assert(!self.writer and self.readers == 0);
        mdb_env_close(self.env);
        self.allocator.destroy(self);
    }

    pub fn begin(self: *Store, mode: api.Mode) api.Error!*Txn {
        // LMDB would block this thread for ever on its writer lock.
        if (mode == .write and self.writer) return error.TransactionActive;
        var txn_opt: ?*MdbTxn = null;
        try check(mdb_txn_begin(self.env, null, if (mode == .read) mdb_rdonly else 0, &txn_opt));
        const raw = txn_opt orelse return error.StorageFailure;
        errdefer mdb_txn_abort(raw);
        const txn = try self.allocator.create(Txn);
        txn.* = .{ .store = self, .txn = raw, .write = mode == .write };
        if (mode == .write) self.writer = true else self.readers += 1;
        return txn;
    }
};

pub const Txn = struct {
    store: *Store,
    txn: *MdbTxn,
    write: bool,
    cursors: u32 = 0,

    pub fn get(self: *Txn, key: []const u8) api.Error!?[]const u8 {
        var k = val(key);
        var v: Val = .{ .size = 0, .data = null };
        const rc = mdb_get(self.txn, self.store.dbi, &k, &v);
        if (rc == mdb_notfound) return null;
        try check(rc);
        return slice(v);
    }

    pub fn put(self: *Txn, key: []const u8, value: []const u8) api.Error!void {
        if (!self.write) return error.ReadOnly;
        var k = val(key);
        var v = val(value);
        try check(mdb_put(self.txn, self.store.dbi, &k, &v, 0));
    }

    pub fn delete(self: *Txn, key: []const u8) api.Error!bool {
        if (!self.write) return error.ReadOnly;
        var k = val(key);
        const rc = mdb_del(self.txn, self.store.dbi, &k, null);
        if (rc == mdb_notfound) return false;
        try check(rc);
        return true;
    }

    /// LMDB has no public check of its tree, so this returns only the
    /// number of entries it keeps; `api.Txn.checkIntegrity` compares it with
    /// what cursors find.
    pub fn checkIntegrity(self: *Txn, _: std.mem.Allocator) api.Error!u64 {
        var stat: Stat = .{};
        try check(mdb_stat(self.txn, self.store.dbi, &stat));
        return stat.entries;
    }

    pub fn cursor(self: *Txn) api.Error!*Cursor {
        var c: ?*MdbCursor = null;
        try check(mdb_cursor_open(self.txn, self.store.dbi, &c));
        const cur = self.store.allocator.create(Cursor) catch |err| {
            mdb_cursor_close(c.?);
            return err;
        };
        cur.* = .{ .txn = self, .cursor = c.? };
        self.cursors += 1;
        return cur;
    }

    pub fn commit(self: *Txn) api.Error!void {
        if (self.cursors != 0) return error.CursorsOpen;
        const rc = mdb_txn_commit(self.txn);
        self.finish();
        try check(rc);
    }

    pub fn abort(self: *Txn) void {
        std.debug.assert(self.cursors == 0);
        mdb_txn_abort(self.txn);
        self.finish();
    }

    fn finish(self: *Txn) void {
        const store = self.store;
        if (self.write) store.writer = false else store.readers -= 1;
        store.allocator.destroy(self);
    }
};

pub const Cursor = struct {
    txn: *Txn,
    cursor: *MdbCursor,

    fn move(self: *Cursor, op: c_int, key: ?[]const u8) api.Error!?api.Entry {
        var k: Val = if (key) |bytes| val(bytes) else .{ .size = 0, .data = null };
        var v: Val = .{ .size = 0, .data = null };
        const rc = mdb_cursor_get(self.cursor, &k, &v, op);
        if (rc == mdb_notfound) return null;
        try check(rc);
        return .{ .key = slice(k), .value = slice(v) };
    }

    pub fn first(self: *Cursor) api.Error!?api.Entry {
        return self.move(op_first, null);
    }
    pub fn last(self: *Cursor) api.Error!?api.Entry {
        return self.move(op_last, null);
    }
    pub fn seek(self: *Cursor, key: []const u8) api.Error!?api.Entry {
        return self.move(op_set_range, key);
    }
    pub fn next(self: *Cursor) api.Error!?api.Entry {
        return self.move(op_next, null);
    }
    pub fn prev(self: *Cursor) api.Error!?api.Entry {
        return self.move(op_prev, null);
    }

    pub fn close(self: *Cursor) void {
        mdb_cursor_close(self.cursor);
        self.txn.cursors -= 1;
        self.txn.store.allocator.destroy(self);
    }
};

test "system errors follow the running system's errno values" {
    try std.testing.expectError(error.FileNotFound, check(errno(.NOENT)));
    try std.testing.expectError(error.DatabaseLocked, check(errno(.AGAIN)));
    try std.testing.expectError(error.Deadlock, check(errno(.DEADLK)));
    try std.testing.expectError(error.StorageFailure, check(errno(.IO)));
}

test "Store.begin aborts the LMDB transaction if Txn allocation fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const written = std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/db\x00", .{&tmp.sub_path}) catch unreachable;
    const path: [:0]const u8 = path_buf[0 .. written.len - 1 :0];

    const store = try Store.open(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .path = path,
        .engine = .lmdb,
        .durability = .off,
    });
    defer store.close();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    store.allocator = failing.allocator();
    for (0..140) |_| {
        try std.testing.expectError(error.OutOfMemory, store.begin(.read));
    }
    store.allocator = std.testing.allocator;
    const txn = try store.begin(.read);
    txn.abort();
}
