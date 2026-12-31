//! Test runner for `zig build coverage`: runs every test and reports which
//! lines of the library ran.
//!
//! Usage: <test binary> <minimum percent> <summary.md> <lcov.info>
//!
//! Run from the repository root (x86-64 Linux only). It works like kcov, but
//! inside the test process: the debug information of the binary says at which
//! addresses the code of each line starts. The runner puts a breakpoint at
//! each of them. The first time a line is reached, the breakpoint's signal
//! handler marks the address and puts the original instruction back.
//!
//! Only code under `src/` counts, and test code does not: files that end in
//! `_test.zig`, `test` blocks, and the helpers below them (see `TestCode`).
//! Zig does not compile a function that nothing calls, so such a function has
//! no lines here. The summary lists these functions, together with those that
//! only run at compile time.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const testing = std.testing;
const Allocator = std.mem.Allocator;

comptime {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) @compileError("coverage needs x86-64 Linux");
}

const source_root = "src/";
const test_file_suffix = "_test.zig";
const max_source_bytes = 16 << 20;
const write_buffer_len = 4096;
const percent = 100;
/// The x86 instruction `int3`.
const breakpoint: u8 = 0xcc;

const io = std.Io.Threaded.global_single_threaded.io();

var logged_errors: usize = 0;

pub const std_options: std.Options = .{ .logFn = log };

pub fn main(init: std.process.Init.Minimal) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const gpa = arena.allocator();
    const args = try init.args.toSlice(gpa);
    if (args.len != 4) return error.InvalidArguments;
    const minimum = try std.fmt.parseInt(u8, args[1], 10);

    const files = try findLines(gpa);
    try setBreakpoints();
    const failed = runTests(init);
    try collectLines(gpa, files);

    try writeFile(args[2], files, writeSummary);
    try writeFile(args[3], files, writeLcov);
    if (failed) std.process.exit(1);
    const total = Count.ofAll(files);
    if (total.covered * percent < total.lines * minimum) {
        std.debug.print("line coverage {f} is below {d} %\n", .{ total, minimum });
        std.process.exit(1);
    }
}

// --- running the tests ---------------------------------------------------

/// Runs every test. True if one failed.
fn runTests(init: std.process.Init.Minimal) bool {
    var failed: usize = 0;
    var skipped: usize = 0;
    for (builtin.test_functions) |test_function| {
        testing.allocator_instance = .init(std.heap.page_allocator, .{});
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
        testing.environ = init.environ;
        testing.log_level = .warn;
        if (test_function.func()) |_| {} else |err| switch (err) {
            error.SkipZigTest => skipped += 1,
            else => {
                failed += 1;
                std.debug.print("{s}: {t}\n", .{ test_function.name, err });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
        testing.io_instance.deinit();
        if (testing.allocator_instance.deinit() != 0) {
            failed += 1;
            std.debug.print("{s}: memory leak\n", .{test_function.name});
        }
    }
    if (failed == 0 and logged_errors == 0) return false;
    std.debug.print("{d} tests, {d} skipped, {d} failed, {d} errors logged\n", .{ builtin.test_functions.len, skipped, failed, logged_errors });
    return true;
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) logged_errors += 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) std.log.defaultLog(level, scope, format, args);
}

/// Called by `std.testing.fuzz`: runs the corpus and an empty input.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}

// --- breakpoints ---------------------------------------------------------

/// A place where the code of a line starts.
const Site = struct {
    address: usize,
    /// Index into the files that `findLines` returns.
    file: usize,
    line: u32,
    original: u8 = undefined,
    ran: bool = false,

    fn byAddress(_: void, a: Site, b: Site) bool {
        return a.address < b.address;
    }
};

/// Sorted by address. Global for the signal handler.
var sites: []Site = &.{};

/// Fills `sites` with all code of the library in this program, and returns
/// the files it comes from, in order of path.
fn findLines(gpa: Allocator) ![]File {
    const program = try std.Io.Dir.cwd().openFile(io, "/proc/self/exe", .{});
    defer program.close(io);
    var elf: std.debug.ElfFile = try .load(gpa, io, program, null, &.none);
    const dwarf = &(elf.dwarf orelse return error.MissingDebugInfo);
    try dwarf.open(gpa, elf.endian);
    const slide = try (try std.debug.getSelfDebugInfo()).getModuleSlide(io, @returnAddress());

    const root = try std.process.currentPathAlloc(io, gpa);
    const files = try findSources(gpa);
    var found: std.ArrayList(Site) = .empty;
    for (dwarf.compile_unit_list.items) |*unit| {
        dwarf.populateSrcLocCache(gpa, elf.endian, unit) catch |err| switch (err) {
            error.MissingDebugInfo => continue,
            else => |e| return e,
        };
        const lines = &unit.src_loc_cache.?;
        // Index into `files` for each file of the unit, if it is one of them.
        const indexes = try gpa.alloc(?usize, lines.files.len);
        for (lines.files, indexes) |entry, *index| {
            const path = try std.fs.path.resolve(gpa, &.{ root, lines.directories[entry.dir_index].path, entry.path });
            index.* = for (files, 0..) |file, i| {
                if (std.mem.eql(u8, path, try std.fs.path.resolve(gpa, &.{ root, file.path }))) break i;
            } else null;
        }
        for (lines.line_table.keys(), lines.line_table.values()) |address, entry| {
            if (entry.isInvalid() or entry.line == 0) continue;
            const file = indexes[entry.file - @intFromBool(lines.version < 5)] orelse continue;
            if (files[file].test_code.contains(entry.line)) continue;
            try found.append(gpa, .{ .address = address + slide, .file = file, .line = entry.line });
        }
    }
    std.mem.sort(Site, found.items, {}, Site.byAddress);
    sites = found.items;
    return files;
}

fn setBreakpoints() !void {
    if (sites.len == 0) return error.NoCodeFound;
    const page = std.heap.pageSize();
    const start = std.mem.alignBackward(usize, sites[0].address, page);
    const end = std.mem.alignForward(usize, sites[sites.len - 1].address + 1, page);
    const code: [*]u8 = @ptrFromInt(start);
    if (linux.errno(linux.mprotect(code, end - start, .{ .READ = true, .WRITE = true, .EXEC = true })) != .SUCCESS) return error.CodeNotWritable;

    const action: linux.Sigaction = .{
        .handler = .{ .sigaction = onBreakpoint },
        .mask = linux.sigemptyset(),
        .flags = linux.SA.SIGINFO,
    };
    if (linux.errno(linux.sigaction(.TRAP, &action, null)) != .SUCCESS) return error.SignalHandlerRefused;
    for (sites) |*site| {
        const byte: *volatile u8 = @ptrFromInt(site.address);
        site.original = byte.*;
        byte.* = breakpoint;
    }
}

/// Moves what ran from `sites` to the lines of `files`.
fn collectLines(gpa: Allocator, files: []File) !void {
    for (sites) |site| {
        const line = try files[site.file].lines.getOrPut(gpa, site.line);
        line.value_ptr.* = site.ran or (line.found_existing and line.value_ptr.*);
    }
}

/// The start of the kernel's `ucontext_t` on x86-64.
const SignalContext = extern struct {
    flags: usize,
    link: usize,
    stack: [3]usize,
    registers_before_ip: [16]usize,
    instruction_pointer: usize,
};

fn onBreakpoint(_: linux.SIG, _: *const linux.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    const signal: *SignalContext = @ptrCast(@alignCast(context.?));
    const address = signal.instruction_pointer - 1;
    const index = std.sort.binarySearch(Site, sites, address, struct {
        fn compare(key: usize, site: Site) std.math.Order {
            return std.math.order(key, site.address);
        }
    }.compare) orelse @panic("a breakpoint that the coverage runner did not set");
    const site = &sites[index];
    @as(*volatile u8, @ptrFromInt(address)).* = site.original;
    site.ran = true;
    // Run the original instruction now.
    signal.instruction_pointer = address;
}

// --- sources --------------------------------------------------------------

/// Every source file of the library that is not a test file.
fn findSources(gpa: Allocator) ![]File {
    var dir = try std.Io.Dir.cwd().openDir(io, source_root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    var files: std.ArrayList(File) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig") or std.mem.endsWith(u8, entry.path, test_file_suffix)) continue;
        const path = try std.fs.path.join(gpa, &.{ source_root, entry.path });
        const source = try std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(max_source_bytes), .of(u8), 0);
        const tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig });
        const test_code: TestCode = try .find(gpa, &tree);
        try files.append(gpa, .{ .path = path, .test_code = test_code, .functions = try findFunctions(gpa, &tree, test_code) });
    }
    std.mem.sort(File, files.items, {}, File.byPath);
    return files.items;
}

const Range = struct {
    first: u32,
    last: u32,

    fn of(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) Range {
        return .{ .first = lineOf(tree, tree.firstToken(node)), .last = lineOf(tree, tree.lastToken(node)) };
    }

    fn lineOf(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) u32 {
        return @intCast(tree.tokenLocation(0, token).line + 1);
    }

    fn contains(self: Range, line: u32) bool {
        return line >= self.first and line <= self.last;
    }
};

/// The lines of a file that belong to its tests: every `test` block, and
/// everything from the first declaration for tests on. That is
/// `const testing = std.testing`, or the first `test` in a file without it.
const TestCode = struct {
    blocks: []const Range,
    start: u32,

    fn find(gpa: Allocator, tree: *const std.zig.Ast) !TestCode {
        var blocks: std.ArrayList(Range) = .empty;
        var testing_line: ?u32 = null;
        for (tree.rootDecls()) |node| {
            if (tree.nodeTag(node) == .test_decl) {
                try blocks.append(gpa, .of(tree, node));
            } else if (std.mem.eql(u8, tree.getNodeSource(node), "const testing = std.testing")) {
                testing_line = Range.of(tree, node).first;
            }
        }
        const none = std.math.maxInt(u32);
        return .{
            .blocks = blocks.items,
            .start = testing_line orelse if (blocks.items.len > 0) blocks.items[0].first else none,
        };
    }

    fn contains(self: TestCode, line: u32) bool {
        if (line >= self.start) return true;
        return for (self.blocks) |block| {
            if (block.contains(line)) break true;
        } else false;
    }
};

const Function = struct { name: []const u8, lines: Range };

fn findFunctions(gpa: Allocator, tree: *const std.zig.Ast, test_code: TestCode) ![]Function {
    var functions: std.ArrayList(Function) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        const lines: Range = .of(tree, node);
        if (test_code.contains(lines.first)) continue;
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const name = tree.fullFnProto(&buffer, node).?.name_token orelse continue;
        try functions.append(gpa, .{ .name = tree.tokenSlice(name), .lines = lines });
    }
    return functions.items;
}

// --- reports -------------------------------------------------------------

const File = struct {
    path: []const u8,
    test_code: TestCode,
    functions: []const Function,
    /// Line number -> true if it ran.
    lines: std.array_hash_map.Auto(u32, bool) = .empty,

    fn byPath(_: void, a: File, b: File) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn hasCode(self: *const File, range: Range) bool {
        return for (self.lines.keys()) |line| {
            if (range.contains(line)) break true;
        } else false;
    }
};

const Count = struct {
    lines: usize = 0,
    covered: usize = 0,

    fn of(file: File) Count {
        var count: Count = .{ .lines = file.lines.count() };
        for (file.lines.values()) |ran| count.covered += @intFromBool(ran);
        return count;
    }

    fn ofAll(files: []const File) Count {
        var count: Count = .{};
        for (files) |file| {
            const one = of(file);
            count.lines += one.lines;
            count.covered += one.covered;
        }
        return count;
    }

    pub fn format(self: Count, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const share = @as(f64, @floatFromInt(self.covered * percent)) / @as(f64, @floatFromInt(@max(self.lines, 1)));
        try writer.print("{d:.1} % ({d} of {d} lines)", .{ share, self.covered, self.lines });
    }
};

fn writeFile(path: []const u8, files: []const File, comptime writeTo: fn (*std.Io.Writer, []const File) std.Io.Writer.Error!void) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [write_buffer_len]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writeTo(&writer.interface, files);
    try writer.interface.flush();
}

fn writeSummary(writer: *std.Io.Writer, files: []const File) std.Io.Writer.Error!void {
    try writer.print("Line coverage: {f}\n\n| File | Coverage |\n| --- | --- |\n", .{Count.ofAll(files)});
    for (files) |file| {
        if (file.lines.count() > 0) try writer.print("| {s} | {f} |\n", .{ file.path, Count.of(file) });
    }
    try writer.writeAll("\nFunctions that no test calls at run time (not in the numbers above):\n\n");
    for (files) |file| for (file.functions) |function| {
        if (!file.hasCode(function.lines)) try writer.print("- `{s}` ({s}:{d})\n", .{ function.name, file.path, function.lines.first });
    };
}

fn writeLcov(writer: *std.Io.Writer, files: []const File) std.Io.Writer.Error!void {
    for (files) |file| {
        try writer.print("SF:{s}\n", .{file.path});
        for (file.lines.keys(), file.lines.values()) |line, ran| try writer.print("DA:{d},{d}\n", .{ line, @intFromBool(ran) });
        try writer.writeAll("end_of_record\n");
    }
}
