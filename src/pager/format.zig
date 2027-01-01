//! On-disk page and database header format.
//!
//! A database file is an array of fixed-size pages numbered from 0. The page
//! size is chosen when the database is created and stored in the header.
//! All integers are little-endian. See docs/storage-format.md for the full
//! layout and the reasoning behind it.
//!
//! Every page starts with a `PageHeader`:
//!
//! | Offset | Size | Field                                            |
//! |--------|------|--------------------------------------------------|
//! | 0      | 4    | CRC-32C of bytes [4, page_size)                  |
//! | 4      | 1    | page type (`PageType`)                           |
//! | 5      | 1    | flags (reserved, must be 0)                      |
//! | 6      | 2    | reserved, must be 0                              |
//! | 8      | 4    | page number (detects misdirected writes)         |
//! | 12     | 4    | reserved, must be 0                              |
//! | 16     | 8    | LSN of the last change (set by the WAL, later)   |
//!
//! Page 0 is the header page. Its payload starts with `DatabaseHeader`.

const std = @import("std");
const builtin = @import("builtin");

/// CRC-32C (Castagnoli): the standard library's implementation, or the
/// ARMv8 CRC32C instructions when the target has them (Apple silicon and
/// most 64-bit Arm servers). Same results either way; see the tests below.
pub const Crc = if (has_arm_crc) ArmCrc32c else SoftCrc;

const SoftCrc = std.hash.crc.@"CRC-32/ISCSI";
const has_arm_crc = builtin.cpu.arch == .aarch64 and std.Target.aarch64.featureSetHas(builtin.cpu.features, .crc);

/// Reflected CRC-32C polynomial: the form the hardware instructions use.
const reflected_poly: u32 = 0x82F63B78;
/// Independent streams in one interleaved step. The CRC32C instruction
/// has a latency of about three cycles and a throughput of one per cycle,
/// so three dependency chains keep it busy.
const stream_count = 3;
/// Bytes each stream covers in one step.
const stream_block: usize = 256;
const byte_bits = 8;
const word = @sizeOf(u64);

/// The CRC register after feeding `bytes` zero bytes, starting from
/// `state`. Bit-at-a-time; used only at compile time to build tables.
fn shiftZeros(state: u32, bytes: usize) u32 {
    var s = state;
    for (0..bytes * byte_bits) |_| s = if (s & 1 != 0) (s >> 1) ^ reflected_poly else s >> 1;
    return s;
}

/// Feeding zero bytes is linear in the register, so it is a 32x32 bit
/// matrix; stored as four byte-indexed tables.
const ShiftTable = [4][256]u32;

fn makeShiftTable(comptime bytes: usize) ShiftTable {
    @setEvalBranchQuota(20_000_000);
    const register_bits = 32;
    var basis: [register_bits]u32 = undefined;
    for (0..register_bits) |i| basis[i] = shiftZeros(@as(u32, 1) << @intCast(i), bytes);
    var table: ShiftTable = undefined;
    for (0..4) |k| {
        for (0..256) |b| {
            var v: u32 = 0;
            for (0..byte_bits) |bit| {
                if ((b >> @intCast(bit)) & 1 != 0) v ^= basis[k * byte_bits + bit];
            }
            table[k][b] = v;
        }
    }
    return table;
}

const shift_one_block = makeShiftTable(stream_block);
const shift_two_blocks = makeShiftTable(2 * stream_block);

inline fn applyShift(table: *const ShiftTable, s: u32) u32 {
    return table[0][s & 0xff] ^ table[1][(s >> 8) & 0xff] ^ table[2][(s >> 16) & 0xff] ^ table[3][s >> 24];
}

inline fn crcWord(c: u32, d: u64) u32 {
    return asm ("crc32cx %[ret:w], %[c:w], %[d]"
        : [ret] "=r" (-> u32),
        : [c] "r" (c),
          [d] "r" (d),
    );
}

inline fn crcByte(c: u32, d: u8) u32 {
    const wide: u32 = d;
    return asm ("crc32cb %[ret:w], %[c:w], %[d:w]"
        : [ret] "=r" (-> u32),
        : [c] "r" (c),
          [d] "r" (wide),
    );
}

const ArmCrc32c = struct {
    state: u32,

    const initial: u32 = 0xffffffff;

    pub fn init() ArmCrc32c {
        return .{ .state = initial };
    }

    /// Three streams over consecutive blocks A, B and C, then
    /// crc(A B C) = shift(crc A, 2 blocks) ^ shift(crc B from 0, 1 block)
    /// ^ crc C from 0, because feeding data is linear in the register.
    pub fn update(self: *ArmCrc32c, bytes: []const u8) void {
        var c = self.state;
        var i: usize = 0;
        const step = stream_count * stream_block;
        while (i + step <= bytes.len) : (i += step) {
            var a = c;
            var b: u32 = 0;
            var d: u32 = 0;
            var j: usize = 0;
            while (j < stream_block) : (j += word) {
                a = crcWord(a, std.mem.readInt(u64, bytes[i + j ..][0..word], .little));
                b = crcWord(b, std.mem.readInt(u64, bytes[i + stream_block + j ..][0..word], .little));
                d = crcWord(d, std.mem.readInt(u64, bytes[i + 2 * stream_block + j ..][0..word], .little));
            }
            c = applyShift(&shift_two_blocks, a) ^ applyShift(&shift_one_block, b) ^ d;
        }
        while (i + word <= bytes.len) : (i += word) c = crcWord(c, std.mem.readInt(u64, bytes[i..][0..word], .little));
        while (i < bytes.len) : (i += 1) c = crcByte(c, bytes[i]);
        self.state = c;
    }

    pub fn final(self: *ArmCrc32c) u32 {
        return ~self.state;
    }

    pub fn hash(bytes: []const u8) u32 {
        var crc = init();
        crc.update(bytes);
        return crc.final();
    }
};

test "interleaved CRC-32C matches the reference on long inputs and splits" {
    const long_len = 3 * stream_count * stream_block + 77;
    var data: [long_len]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0xC4C);
    prng.random().bytes(&data);
    var len: usize = 0;
    while (len <= data.len) : (len += 37) {
        try std.testing.expectEqual(SoftCrc.hash(data[0..len]), Crc.hash(data[0..len]));
        var crc = Crc.init();
        crc.update(data[0 .. len / 2]);
        crc.update(data[len / 2 .. len]);
        try std.testing.expectEqual(SoftCrc.hash(data[0..len]), crc.final());
    }
    // Every page size the format allows.
    var page_size: usize = min_page_size;
    var page: [max_page_size]u8 = undefined;
    prng.random().bytes(&page);
    while (page_size <= max_page_size) : (page_size *= 2) {
        try std.testing.expectEqual(SoftCrc.hash(page[0..page_size]), Crc.hash(page[0..page_size]));
    }
}

test "CRC-32C matches the standard library on every length and split" {
    var data: [300]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 131 +% 7);
    for (0..data.len) |len| {
        try std.testing.expectEqual(SoftCrc.hash(data[0..len]), Crc.hash(data[0..len]));
        var crc = Crc.init();
        crc.update(data[0 .. len / 3]);
        crc.update(data[len / 3 .. len]);
        try std.testing.expectEqual(SoftCrc.hash(data[0..len]), crc.final());
    }
}

pub const PageNumber = u32;
pub const Lsn = u64;

/// Page 0 holds the database header.
pub const header_page_number: PageNumber = 0;
/// Marks "no page" in page-number fields such as the freelist head. Page 0
/// can never be on the freelist, so it doubles as the sentinel.
pub const null_page: PageNumber = header_page_number;

pub const min_page_size: u32 = 512;
pub const max_page_size: u32 = 65536;
pub const default_page_size: u32 = 4096;

/// Version of the on-disk format. There is no compatibility promise before
/// v1.0: a file with any other version is refused (see docs/plan.md).
pub const format_version: u32 = 1;

/// Identifies a Zite database file. Exactly `magic_len` bytes.
pub const magic = "Zite database\x00\x00\x01";
pub const magic_len = 16;
comptime {
    std.debug.assert(magic.len == magic_len);
}

pub const PageType = enum(u8) {
    /// A zeroed page: never written, or allocated and not yet initialized.
    /// Reading one where a typed page is expected is an error.
    unused = 0,
    header = 1,
    freelist = 2,
    /// Values from here up are reserved for storage engines.
    first_engine_type = 16,
    _,
};

pub const PageHeader = struct {
    checksum: u32,
    page_type: PageType,
    page_number: PageNumber,
    lsn: Lsn,

    pub const size = 24;

    const checksum_offset = 0;
    const type_offset = 4;
    const flags_offset = 5;
    const reserved_a_offset = 6;
    const page_number_offset = 8;
    const reserved_b_offset = 12;
    const lsn_offset = 16;
    /// The checksum covers everything after itself.
    const checksummed_from = type_offset;

    const reserved_a_len = 2;
    const reserved_b_len = 4;

    pub fn decode(page: []const u8) PageHeader {
        std.debug.assert(page.len >= size);
        return .{
            .checksum = std.mem.readInt(u32, page[checksum_offset..][0..4], .little),
            .page_type = @fromBackingInt(@intCast(page[type_offset])),
            .page_number = std.mem.readInt(PageNumber, page[page_number_offset..][0..4], .little),
            .lsn = std.mem.readInt(Lsn, page[lsn_offset..][0..8], .little),
        };
    }

    /// Writes every field except the checksum; `seal` computes that.
    pub fn encode(self: PageHeader, page: []u8) void {
        std.debug.assert(page.len >= size);
        page[type_offset] = @backingInt(self.page_type);
        page[flags_offset] = 0;
        @memset(page[reserved_a_offset..][0..reserved_a_len], 0);
        std.mem.writeInt(PageNumber, page[page_number_offset..][0..4], self.page_number, .little);
        @memset(page[reserved_b_offset..][0..reserved_b_len], 0);
        std.mem.writeInt(Lsn, page[lsn_offset..][0..8], self.lsn, .little);
    }
};

pub const PageError = error{
    /// The stored checksum does not match the page contents: a torn write,
    /// bit rot, or a page that was never written.
    ChecksumMismatch,
    /// The page is intact but claims a different page number: a write
    /// landed at the wrong offset.
    MisdirectedPage,
    /// The page is intact but has an unexpected type.
    UnexpectedPageType,
};

pub fn computeChecksum(page: []const u8) u32 {
    return Crc.hash(page[PageHeader.checksummed_from..]);
}

/// Computes and stores the checksum. Call after the page's final edit and
/// before writing it out.
pub fn seal(page: []u8) void {
    std.mem.writeInt(u32, page[PageHeader.checksum_offset..][0..4], computeChecksum(page), .little);
}

/// Checks the checksum and page number. Returns the decoded header.
pub fn verify(page: []const u8, expected_number: PageNumber) PageError!PageHeader {
    const header = PageHeader.decode(page);
    if (header.checksum != computeChecksum(page)) return error.ChecksumMismatch;
    if (header.page_number != expected_number) return error.MisdirectedPage;
    return header;
}

/// Initializes `page` as an empty page of `page_type`: zeroed payload,
/// fresh header. The caller seals it after filling in the payload.
pub fn initPage(page: []u8, page_type: PageType, number: PageNumber) void {
    @memset(page, 0);
    (PageHeader{ .checksum = 0, .page_type = page_type, .page_number = number, .lsn = 0 }).encode(page);
}

pub fn payload(page: []u8) []u8 {
    return page[PageHeader.size..];
}

pub fn payloadConst(page: []const u8) []const u8 {
    return page[PageHeader.size..];
}

pub fn isValidPageSize(page_size: u32) bool {
    return page_size >= min_page_size and page_size <= max_page_size and std.math.isPowerOfTwo(page_size);
}

/// Fields stored in the payload of page 0.
///
/// | Payload offset | Size | Field                                  |
/// |----------------|------|----------------------------------------|
/// | 0              | 16   | magic                                  |
/// | 16             | 4    | format version                         |
/// | 20             | 4    | page size                              |
/// | 24             | 4    | page count (including page 0)          |
/// | 28             | 4    | freelist head page (0 = empty)         |
/// | 32             | 4    | freelist length                        |
/// | 36             | 4    | reserved, must be 0                    |
/// | 40             | 8    | change counter (bumped on every flush) |
pub const DatabaseHeader = struct {
    page_size: u32,
    page_count: PageNumber,
    freelist_head: PageNumber,
    freelist_count: u32,
    change_counter: u64,

    const magic_offset = 0;
    const version_offset = 16;
    const page_size_offset = 20;
    const page_count_offset = 24;
    const freelist_head_offset = 28;
    const freelist_count_offset = 32;
    const reserved_offset = 36;
    const change_counter_offset = 40;
    const reserved_len = 4;

    /// Bytes of payload the header occupies.
    pub const encoded_size = 48;

    /// Bytes to read from the start of the file to learn the page size.
    /// The whole page is read and checksummed after that.
    pub const probe_size = PageHeader.size + encoded_size;

    comptime {
        std.debug.assert(probe_size <= min_page_size);
    }

    pub const DecodeError = error{
        /// The file does not start with the Zite magic.
        NotADatabase,
        /// The file was written by an incompatible format version.
        UnsupportedFormatVersion,
        /// The stored page size is not a power of two in the allowed range.
        InvalidPageSize,
        /// A field is out of range for this file.
        CorruptHeader,
    };

    /// Decodes the header from the first `probe_size` bytes of the file.
    /// Does not verify the page checksum (the page size is not known yet);
    /// callers read the full page and call `verify` afterwards.
    pub fn decode(probe: []const u8) DecodeError!DatabaseHeader {
        if (probe.len < probe_size) return error.NotADatabase;
        const fields = probe[PageHeader.size..];
        if (!std.mem.eql(u8, fields[magic_offset..][0..magic_len], magic)) return error.NotADatabase;
        const version = std.mem.readInt(u32, fields[version_offset..][0..4], .little);
        if (version != format_version) return error.UnsupportedFormatVersion;
        const header: DatabaseHeader = .{
            .page_size = std.mem.readInt(u32, fields[page_size_offset..][0..4], .little),
            .page_count = std.mem.readInt(PageNumber, fields[page_count_offset..][0..4], .little),
            .freelist_head = std.mem.readInt(PageNumber, fields[freelist_head_offset..][0..4], .little),
            .freelist_count = std.mem.readInt(u32, fields[freelist_count_offset..][0..4], .little),
            .change_counter = std.mem.readInt(u64, fields[change_counter_offset..][0..8], .little),
        };
        if (!isValidPageSize(header.page_size)) return error.InvalidPageSize;
        try header.validate();
        return header;
    }

    /// Checks relations between fields.
    pub fn validate(self: DatabaseHeader) DecodeError!void {
        if (self.page_count == 0) return error.CorruptHeader;
        if (self.freelist_head >= self.page_count) return error.CorruptHeader;
        if (self.freelist_count >= self.page_count) return error.CorruptHeader;
        if ((self.freelist_head == null_page) != (self.freelist_count == 0)) return error.CorruptHeader;
    }

    /// Writes the header page: page header plus database header. Seals it.
    pub fn encodePage(self: DatabaseHeader, page: []u8) void {
        std.debug.assert(page.len == self.page_size);
        initPage(page, .header, header_page_number);
        const fields = payload(page);
        @memcpy(fields[magic_offset..][0..magic_len], magic);
        std.mem.writeInt(u32, fields[version_offset..][0..4], format_version, .little);
        std.mem.writeInt(u32, fields[page_size_offset..][0..4], self.page_size, .little);
        std.mem.writeInt(PageNumber, fields[page_count_offset..][0..4], self.page_count, .little);
        std.mem.writeInt(PageNumber, fields[freelist_head_offset..][0..4], self.freelist_head, .little);
        std.mem.writeInt(u32, fields[freelist_count_offset..][0..4], self.freelist_count, .little);
        @memset(fields[reserved_offset..][0..reserved_len], 0);
        std.mem.writeInt(u64, fields[change_counter_offset..][0..8], self.change_counter, .little);
        seal(page);
    }
};

/// Payload of a freelist page: the number of the next free page.
pub const FreelistPage = struct {
    pub fn next(page: []const u8) PageNumber {
        return std.mem.readInt(PageNumber, payloadConst(page)[0..4], .little);
    }

    pub fn setNext(page: []u8, next_page: PageNumber) void {
        std.mem.writeInt(PageNumber, payload(page)[0..4], next_page, .little);
    }
};

const testing = std.testing;

fn testHeader(page_size: u32) DatabaseHeader {
    return .{
        .page_size = page_size,
        .page_count = 10,
        .freelist_head = 7,
        .freelist_count = 2,
        .change_counter = 42,
    };
}

test "database header round-trips for every valid page size" {
    var page_size = min_page_size;
    while (page_size <= max_page_size) : (page_size *= 2) {
        const page = try testing.allocator.alloc(u8, page_size);
        defer testing.allocator.free(page);
        const header = testHeader(page_size);
        header.encodePage(page);

        const decoded = try DatabaseHeader.decode(page[0..DatabaseHeader.probe_size]);
        try testing.expectEqualDeep(header, decoded);
        const page_header = try verify(page, header_page_number);
        try testing.expectEqual(PageType.header, page_header.page_type);
    }
}

test "database header decode rejects bad input with specific errors" {
    var page: [min_page_size]u8 = undefined;
    testHeader(min_page_size).encodePage(&page);

    try testing.expectError(error.NotADatabase, DatabaseHeader.decode(page[0 .. DatabaseHeader.probe_size - 1]));

    var bad = page;
    bad[PageHeader.size] ^= 0xff;
    try testing.expectError(error.NotADatabase, DatabaseHeader.decode(&bad));

    bad = page;
    std.mem.writeInt(u32, bad[PageHeader.size + DatabaseHeader.version_offset ..][0..4], format_version + 1, .little);
    try testing.expectError(error.UnsupportedFormatVersion, DatabaseHeader.decode(&bad));

    for ([_]u32{ 0, min_page_size - 1, min_page_size + 1, max_page_size * 2 }) |page_size| {
        bad = page;
        std.mem.writeInt(u32, bad[PageHeader.size + DatabaseHeader.page_size_offset ..][0..4], page_size, .little);
        try testing.expectError(error.InvalidPageSize, DatabaseHeader.decode(&bad));
    }

    bad = page;
    std.mem.writeInt(u32, bad[PageHeader.size + DatabaseHeader.freelist_head_offset ..][0..4], null_page, .little);
    try testing.expectError(error.CorruptHeader, DatabaseHeader.decode(&bad));
}

test "verify detects torn, flipped and misdirected pages" {
    var page: [min_page_size]u8 = undefined;
    initPage(&page, .freelist, 5);
    FreelistPage.setNext(&page, 9);
    seal(&page);
    _ = try verify(&page, 5);
    try testing.expectEqual(@as(PageNumber, 9), FreelistPage.next(&page));

    try testing.expectError(error.MisdirectedPage, verify(&page, 6));

    var flipped = page;
    flipped[min_page_size - 1] ^= 1;
    try testing.expectError(error.ChecksumMismatch, verify(&flipped, 5));

    // Torn write: the second half of the page still holds old bytes.
    var torn = page;
    @memset(torn[min_page_size / 2 ..], 0xaa);
    try testing.expectError(error.ChecksumMismatch, verify(&torn, 5));

    // A zeroed page never verifies (its checksum would be the CRC of zeros,
    // which is not zero).
    const zeroed: [min_page_size]u8 = @splat(0);
    try testing.expectError(error.ChecksumMismatch, verify(&zeroed, 0));
}

test "page size validation" {
    try testing.expect(isValidPageSize(default_page_size));
    try testing.expect(isValidPageSize(min_page_size));
    try testing.expect(isValidPageSize(max_page_size));
    try testing.expect(!isValidPageSize(min_page_size / 2));
    try testing.expect(!isValidPageSize(max_page_size * 2));
    try testing.expect(!isValidPageSize(default_page_size + 1));
}

/// An input a fuzz test starts from, and what it leads to. The files come
/// from scripts/make_fuzz_corpus.py.
fn Seed(comptime Outcome: type) type {
    return struct { input: []const u8, outcome: Outcome };
}

fn inputs(comptime seeds: anytype) [seeds.len][]const u8 {
    var all: [seeds.len][]const u8 = undefined;
    for (seeds, &all) |seed, *input| input.* = seed.input;
    return all;
}

const header_seeds = [_]Seed(?DatabaseHeader.DecodeError){
    .{ .input = @embedFile("fuzz_corpus/header-valid.bin"), .outcome = null },
    .{ .input = @embedFile("fuzz_corpus/header-largest-page.bin"), .outcome = null },
    .{ .input = @embedFile("fuzz_corpus/header-bad-magic.bin"), .outcome = error.NotADatabase },
    .{ .input = @embedFile("fuzz_corpus/header-newer-version.bin"), .outcome = error.UnsupportedFormatVersion },
    .{ .input = @embedFile("fuzz_corpus/header-bad-page-size.bin"), .outcome = error.InvalidPageSize },
    .{ .input = @embedFile("fuzz_corpus/header-freelist-past-end.bin"), .outcome = error.CorruptHeader },
    .{ .input = @embedFile("fuzz_corpus/header-freelist-without-head.bin"), .outcome = error.CorruptHeader },
};

const page_seeds = [_]Seed(?PageError){
    .{ .input = @embedFile("fuzz_corpus/page-valid.bin"), .outcome = null },
    .{ .input = @embedFile("fuzz_corpus/page-misdirected.bin"), .outcome = error.MisdirectedPage },
    .{ .input = @embedFile("fuzz_corpus/page-flipped-bit.bin"), .outcome = error.ChecksumMismatch },
    .{ .input = @embedFile("fuzz_corpus/page-zeroed.bin"), .outcome = error.ChecksumMismatch },
};

test "the fuzz corpus reaches every outcome of the header and page checks" {
    for (header_seeds) |seed| {
        const result = DatabaseHeader.decode(seed.input);
        if (seed.outcome) |expected| try testing.expectError(expected, result) else _ = try result;
    }
    for (page_seeds) |seed| {
        const number = std.mem.readInt(PageNumber, seed.input[min_page_size..][0..4], .little);
        const result = verify(seed.input[0..min_page_size], number);
        if (seed.outcome) |expected| try testing.expectError(expected, result) else _ = try result;
    }
}

fn fuzzHeaderDecode(_: void, smith: *testing.Smith) anyerror!void {
    var probe: [DatabaseHeader.probe_size]u8 = undefined;
    smith.bytes(&probe);
    // Must never crash; any result is acceptable.
    if (DatabaseHeader.decode(&probe)) |header| {
        try testing.expect(isValidPageSize(header.page_size));
        try header.validate();
    } else |_| {}
}

test "fuzz: database header decode never crashes" {
    try testing.fuzz({}, fuzzHeaderDecode, .{ .corpus = &comptime inputs(header_seeds) });
}

fn fuzzVerify(_: void, smith: *testing.Smith) anyerror!void {
    var page: [min_page_size]u8 = undefined;
    smith.bytes(&page);
    const number = smith.value(PageNumber);
    if (verify(&page, number)) |header| {
        try testing.expectEqual(number, header.page_number);
    } else |_| {}
}

test "fuzz: page verify never crashes" {
    try testing.fuzz({}, fuzzVerify, .{ .corpus = &comptime inputs(page_seeds) });
}

fn fuzzHeaderRoundTrip(_: void, smith: *testing.Smith) anyerror!void {
    const shift = smith.valueRangeAtMost(u5, std.math.log2_int(u32, min_page_size), std.math.log2_int(u32, max_page_size));
    const page_size = @as(u32, 1) << shift;
    const page_count = smith.valueRangeAtMost(PageNumber, 1, std.math.maxInt(PageNumber));
    const freelist_count = smith.valueRangeLessThan(u32, 0, page_count);
    const header: DatabaseHeader = .{
        .page_size = page_size,
        .page_count = page_count,
        .freelist_head = if (freelist_count == 0) null_page else smith.valueRangeLessThan(PageNumber, 1, page_count),
        .freelist_count = freelist_count,
        .change_counter = smith.value(u64),
    };
    const page = try testing.allocator.alloc(u8, page_size);
    defer testing.allocator.free(page);
    header.encodePage(page);
    try testing.expectEqualDeep(header, try DatabaseHeader.decode(page[0..DatabaseHeader.probe_size]));
    _ = try verify(page, header_page_number);
}

test "fuzz: database header encode/decode round-trips" {
    try testing.fuzz({}, fuzzHeaderRoundTrip, .{ .corpus = &.{
        @embedFile("fuzz_corpus/round-trip-smallest.bin"),
        @embedFile("fuzz_corpus/round-trip-largest.bin"),
    } });
}
