//! Optimized Zig 1BRC solution. Output is byte-identical to the Go program's, including its
//! mean of `float(sum / 10) / count` with integer truncation of `sum / 10`.
//!
//! Differences from the faithful port in main.zig, each aimed at a cost the profile showed:
//! - One vector comparison checks the first 16 station-name bytes for ';'. Longer names
//!   continue in 8-byte words, without a branch per byte.
//! - Temperatures are parsed without branches from one 8-byte load (the merykitty trick).
//! - Entries keep the first 16 name bytes inline, so names of up to 16 bytes compare with two
//!   word compares and no pointer chase. The table has 2^15 slots, enough for 1BRC's
//!   10,000-station limit at under one-third load, and fits in L2.
//! - Workers claim small segments from an atomic counter, so slower efficiency cores take
//!   fewer segments instead of finishing last with an equal share.
//!
//! The build produces 1brc-zig-fast, which reads through mmap, and 1brc-zig-fast-pread, which
//! copies each segment into a per-worker buffer with pread instead.

const std = @import("std");
const build_options = @import("build_options");

const table_bits = 15;
const table_shift: u6 = 64 - table_bits;
const table_size: usize = 1 << table_bits;
const segment_size: usize = build_options.segment_kib * 1024;
const worker_count_max: usize = 64;
const station_count_max: usize = 10_000;
const name_mask_table: [32]u8 align(16) = .{
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};

/// Longest line is a 100-byte name, ';', "-99.9", '\n' = 107 bytes. Lines that start within
/// this distance of the end of mapped data are parsed from a zero-padded copy so 8-byte loads
/// stay in bounds.
const line_margin: usize = 128;
const name_len_max: usize = 100;
const line_len_max = name_len_max + ";-99.9\n".len;

const Entry = struct {
    // An aligned 64-byte stride keeps a lookup within one 64-byte block.
    word0: u64 align(64),
    word1: u64,
    name_ptr: [*]const u8,
    sum: i64,
    count: u64,
    name_len: u32,
    /// Minimum temperature and negated maximum, so both can use a vector minimum.
    extrema: @Vector(2, i32),
};

comptime {
    std.debug.assert(@sizeOf(Entry) == 64);
    std.debug.assert(line_margin >= line_len_max + @sizeOf(u64) - 1);
}

/// Slots with `name_len == 0` are empty; their other fields are never read.
const empty_entry: Entry = .{
    .word0 = 0,
    .word1 = 0,
    .name_ptr = undefined,
    .sum = 0,
    .count = 0,
    .name_len = 0,
    .extrema = @splat(0),
};

/// Per-worker state. Station names are copied into `names` on first insert, so table entries
/// never point into an I/O buffer that the next segment overwrites.
const Worker = struct {
    table: []Entry,
    names: []u8,
    names_used: usize,
    buffer: []u8,

    fn storeName(self: *Worker, name: []const u8) [*]const u8 {
        if (self.names.len - self.names_used < name.len) @panic("more than 10,000 stations");
        const stored = self.names[self.names_used..][0..name.len];
        @memcpy(stored, name);
        self.names_used += name.len;
        return stored.ptr;
    }
};

const Shared = struct {
    fd: std.c.fd_t,
    file_len: usize,
    /// The file mapping, or empty in the pread build.
    data: []const u8,
    next_segment: std.atomic.Value(usize),
};

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try init.args.toSlice(arena);
    const path: [:0]const u8 = if (args.len > 1) args[1] else "../1brc/measurements.txt";
    const worker_count: usize = if (args.len > 2)
        try std.fmt.parseInt(usize, args[2], 10)
    else
        try std.Thread.getCpuCount();
    std.debug.assert(worker_count >= 1);
    std.debug.assert(worker_count <= worker_count_max);

    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    // lseek rather than fstat: in Zig 0.17.1, std.c.fstat is void on Linux.
    const end_offset = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end_offset < 0) return error.SeekFailed;
    const file_len: usize = @intCast(end_offset);
    if (file_len == 0) return error.EmptyFile;

    const data: []const u8 = if (build_options.use_pread) &.{} else try mapFile(fd, file_len);
    var shared: Shared = .{
        .fd = fd,
        .file_len = file_len,
        .data = data,
        .next_segment = .init(0),
    };

    var workers: [worker_count_max]Worker = undefined;
    var threads: [worker_count_max]std.Thread = undefined;
    for (workers[0..worker_count], threads[0..worker_count]) |*w, *thread| {
        const allocator = std.heap.page_allocator;
        w.* = .{
            .table = try allocator.alloc(Entry, table_size),
            .names = try allocator.alloc(u8, station_count_max * name_len_max),
            .names_used = 0,
            .buffer = if (build_options.use_pread)
                try allocator.alloc(u8, segment_size + 1 + 2 * line_margin)
            else
                &.{},
        };
        thread.* = try std.Thread.spawn(.{}, worker, .{ &shared, w });
    }
    for (threads[0..worker_count]) |thread| thread.join();

    const totals = try arena.alloc(Entry, table_size);
    @memset(totals, empty_entry);
    for (workers[0..worker_count]) |w| {
        for (w.table) |*entry| {
            if (entry.name_len != 0) mergeEntry(totals, entry);
        }
    }
    try printResults(arena, totals);
}

fn mapFile(fd: std.c.fd_t, size: usize) ![]const u8 {
    const address = std.c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (address == std.c.MAP_FAILED) return error.MapFailed;
    const bytes: [*]const u8 = @ptrCast(address);
    return bytes[0..size];
}

fn worker(shared: *Shared, w: *Worker) void {
    // Zero here rather than in main so each worker faults in its own table pages.
    @memset(w.table, empty_entry);
    while (true) {
        const start = shared.next_segment.fetchAdd(segment_size, .monotonic);
        if (start >= shared.file_len) return;
        const end = @min(start + segment_size, shared.file_len);
        if (build_options.use_pread) {
            readSegment(shared, w, start, end);
        } else {
            mapSegment(shared.data, start, end, w);
        }
    }
}

fn mapSegment(data: []const u8, start: usize, end: usize, w: *Worker) void {
    // Maps the segment's cached pages in one call instead of one fault per 16 KiB page.
    // The segment start is page aligned because segment_size is a multiple of 16 KiB.
    const advise_ptr: *align(std.heap.page_size_min) anyopaque =
        @ptrCast(@alignCast(@constCast(data.ptr + start)));
    _ = std.c.madvise(advise_ptr, end - start, std.c.MADV.WILLNEED);
    processSegment(data, start, end, data.len -| line_margin, w);
}

/// Copies the segment into the worker's buffer with pread: one byte before it (to tell
/// whether the segment starts a line) and line_margin bytes after it (for the line that
/// crosses its end), then zero padding so 8-byte loads never need the padded-copy path.
fn readSegment(shared: *Shared, w: *Worker, start: usize, end: usize) void {
    const read_start = start - @intFromBool(start > 0);
    const read_end = @min(end + line_margin, shared.file_len);
    const length = read_end - read_start;
    var done: usize = 0;
    while (done < length) {
        const offset: i64 = @intCast(read_start + done);
        const got = std.c.pread(shared.fd, w.buffer[done..].ptr, length - done, offset);
        if (got <= 0) @panic("pread failed");
        done += @intCast(got);
    }
    @memset(w.buffer[length..][0..line_margin], 0);
    const first = start - read_start;
    processSegment(w.buffer[0..length], first, first + (end - start), length, w);
}

/// Independent cursors per segment. Each row's start depends on the previous row's length,
/// a chain of about 20 cycles; interleaving lanes lets the core overlap their chains.
const lane_count: usize = build_options.lane_count;

/// Processes every line that starts in [start, end) of `data`. A line may extend past `end`.
/// Lines starting below `safe_end` may be read with 8-byte loads past their end.
/// Lane i takes lines starting in [start + i * width, start + (i + 1) * width).
fn processSegment(data: []const u8, start: usize, end: usize, safe_end: usize, w: *Worker) void {
    const table = w.table.ptr;
    const width = (end - start) / lane_count;
    var cursors: [lane_count]usize = undefined;
    var stops: [lane_count]usize = undefined;
    var limits: [lane_count]usize = undefined;
    inline for (0..lane_count) |lane| {
        cursors[lane] = lineStartAtOrAfter(data, start + lane * width);
        stops[lane] = if (lane + 1 < lane_count) start + (lane + 1) * width else end;
        limits[lane] = @min(stops[lane], safe_end);
    }
    while (true) {
        // Every lane can advance this many rows without checking its boundary again.
        var remaining: usize = limits[0] -| cursors[0];
        inline for (1..lane_count) |lane| {
            remaining = @min(remaining, limits[lane] -| cursors[lane]);
        }
        const rounds = @divFloor(remaining, line_len_max);
        if (rounds == 0) break;
        for (0..rounds) |_| {
            inline for (0..lane_count) |lane| {
                const p = cursors[lane];
                cursors[lane] = p + processLine(table, w, data.ptr + p);
            }
        }
    }
    inline for (0..lane_count) |lane| processLines(data, cursors[lane], stops[lane], safe_end, w);
}

fn lineStartAtOrAfter(data: []const u8, position: usize) usize {
    var p = position;
    if (p > 0) {
        while (p < data.len and data[p - 1] != '\n') p += 1;
    }
    return p;
}

/// Single-cursor loop for what the lanes leave, including lines near the end of the file.
fn processLines(data: []const u8, start: usize, end: usize, safe_end: usize, w: *Worker) void {
    const table = w.table.ptr;
    var p = start;
    const fast_end = @min(end, safe_end);
    while (p < fast_end) {
        p += processLine(table, w, data.ptr + p);
    }
    while (p < end and p < data.len) {
        var padded: [line_margin + 16]u8 = @splat(0);
        const rest = @min(data.len - p, line_margin);
        @memcpy(padded[0..rest], data[p..][0..rest]);
        p += processLine(table, w, &padded);
    }
}

inline fn load(bytes: [*]const u8) u64 {
    return std.mem.readInt(u64, bytes[0..8], .little);
}

/// Returns a word with 0x80 set in each byte that equals ';' (exact for the lowest one).
inline fn semicolons(word: u64) u64 {
    const x = word ^ 0x3B3B3B3B3B3B3B3B;
    return (x -% 0x0101010101010101) & ~x & 0x8080808080808080;
}

/// Parses one line at `bytes` and records it in `table`, which is `w.table.ptr` passed as a
/// local so the hot loop does not reload it through `w`. Returns the line's length
/// including '\n'.
inline fn processLine(table: [*]Entry, w: *Worker, bytes: [*]const u8) usize {
    // Names shorter than 16 bytes are handled with selects, not branches: whether ';' falls in
    // the first or second word is close to a coin flip per row and mispredicted often.
    const ByteVector = @Vector(16, u8);
    const chunk: ByteVector = @bitCast(bytes[0..16].*);
    var word0: u64 = undefined;
    var word1: u64 = undefined;
    var name_len: usize = 0;
    if (build_options.fast_scan) {
        const mask_bits: u16 = @bitCast(chunk == @as(ByteVector, @splat(';')));
        if (mask_bits != 0) {
            name_len = @ctz(mask_bits);
            const mask_vec: ByteVector = name_mask_table[16 - name_len ..][0..16].*;
            const masked_words: [2]u64 = @bitCast(chunk & mask_vec);
            word0 = std.mem.littleToNative(u64, masked_words[0]);
            word1 = std.mem.littleToNative(u64, masked_words[1]);
        } else {
            const words: [2]u64 = @bitCast(chunk);
            word0 = std.mem.littleToNative(u64, words[0]);
            word1 = std.mem.littleToNative(u64, words[1]);
            name_len = 16;
            while (true) : (name_len += 8) {
                const marks = semicolons(load(bytes + name_len));
                if (marks != 0) {
                    name_len += @ctz(marks) >> 3;
                    break;
                }
            }
        }
    } else {
        const words: [2]u64 = @bitCast(chunk);
        word0 = std.mem.littleToNative(u64, words[0]);
        word1 = std.mem.littleToNative(u64, words[1]);
        const matches = @select(
            u8,
            chunk == @as(ByteVector, @splat(';')),
            @as(ByteVector, @splat(255)),
            @as(ByteVector, @splat(0)),
        );
        const marks_by_word: [2]u64 = @bitCast(matches);
        const marks0 = std.mem.littleToNative(u64, marks_by_word[0]);
        const marks1 = std.mem.littleToNative(u64, marks_by_word[1]);
        if ((marks0 | marks1) != 0) {
            const in_first = marks0 != 0;
            const marks = if (in_first) marks0 else marks1;
            const bits: u6 = @intCast(@ctz(marks));
            // Subtracting one flips bits through the first marker; discard that marker bit.
            const mask = (marks ^ (marks -% 1)) >> 1;
            name_len = @as(usize, bits >> 3) + (if (in_first) @as(usize, 0) else 8);
            word0 = if (in_first) word0 & mask else word0;
            word1 = if (in_first) 0 else word1 & mask;
        } else {
            name_len = 16;
            while (true) : (name_len += 8) {
                const marks = semicolons(load(bytes + name_len));
                if (marks != 0) {
                    name_len += @ctz(marks) >> 3;
                    break;
                }
            }
        }
    }

    const entry = findEntry(table, w, word0, word1, bytes, @intCast(name_len));

    // Branch-free parse of [-]d.d or [-]dd.d from one load; '.' lacks bit 4, digits have it.
    const word = load(bytes + name_len + 1);
    const dot: u6 = @intCast(@ctz(~word & 0x10101000));
    const sign: i64 = @as(i64, @bitCast(~word << 59)) >> 63;
    const unsigned_word = word ^ (@as(u64, @bitCast(sign)) & '-');
    const digits = (unsigned_word << (28 - dot)) & 0x0F000F0F00;
    const magnitude: i64 = @intCast(((digits *% 0x640a0001) >> 32) & 0x3FF);
    const temperature = (magnitude ^ sign) - sign;

    updateStats(entry, @intCast(temperature));
    return name_len + 1 + (dot >> 3) + 3;
}

inline fn hashWords(word0: u64, word1: u64) u64 {
    return (word0 ^ std.math.rotl(u64, word1, 29)) *% 0x9E3779B97F4A7C15;
}

inline fn sameName(entry: *const Entry, word0: u64, word1: u64, name: [*]const u8, len: u32) bool {
    if (entry.word0 != word0 or entry.word1 != word1 or entry.name_len != len) return false;
    if (len <= 16) return true;
    return std.mem.eql(u8, entry.name_ptr[16..len], name[16..len]);
}

inline fn findEntry(
    table: [*]Entry,
    w: *Worker,
    word0: u64,
    word1: u64,
    name: [*]const u8,
    len: u32,
) *Entry {
    const index: usize = @intCast(hashWords(word0, word1) >> table_shift);
    const entry = &table[index];
    if (entry.word0 == word0 and entry.word1 == word1 and entry.name_len == len and len <= 16) {
        return entry;
    }
    return findEntrySlow(table, w, index, word0, word1, name, len);
}

noinline fn findEntrySlow(
    table: [*]Entry,
    w: *Worker,
    first_index: usize,
    word0: u64,
    word1: u64,
    name: [*]const u8,
    len: u32,
) *Entry {
    var index = first_index;
    while (true) : (index = (index + 1) & (table_size - 1)) {
        const entry = &table[index];
        // A hit is checked first because it is the common case. Empty slots have
        // name_len == 0 and never match, since every name has at least one byte.
        if (entry.word0 == word0 and entry.word1 == word1 and entry.name_len == len) {
            if (len <= 16 or longNameTailEqual(entry, name)) return entry;
        } else if (entry.name_len == 0) {
            insertEntry(w, entry, word0, word1, name, len);
            return entry;
        }
    }
}

inline fn updateStats(entry: *Entry, temperature: i16) void {
    const extrema: @Vector(2, i32) = .{ temperature, -@as(i32, temperature) };
    entry.extrema = @min(entry.extrema, extrema);
    entry.sum += temperature;
    entry.count += 1;
}

/// Kept out of line so the hot loop does not carry setup for names longer than 16 bytes.
noinline fn longNameTailEqual(entry: *const Entry, name: [*]const u8) bool {
    return std.mem.eql(u8, entry.name_ptr[16..entry.name_len], name[16..entry.name_len]);
}

/// Runs once per station per worker, so it is kept out of the hot loop.
noinline fn insertEntry(
    w: *Worker,
    entry: *Entry,
    word0: u64,
    word1: u64,
    name: [*]const u8,
    len: u32,
) void {
    entry.* = .{
        .word0 = word0,
        .word1 = word1,
        .name_ptr = w.storeName(name[0..len]),
        .sum = 0,
        .count = 0,
        .name_len = len,
        .extrema = @splat(std.math.maxInt(i32)),
    };
}

fn mergeEntry(totals: []Entry, source: *const Entry) void {
    var index: usize = @intCast(hashWords(source.word0, source.word1) >> table_shift);
    while (true) : (index = (index + 1) & (table_size - 1)) {
        const entry = &totals[index];
        if (entry.name_len == 0) {
            entry.* = source.*;
            return;
        }
        if (sameName(entry, source.word0, source.word1, source.name_ptr, source.name_len)) {
            entry.extrema = @min(entry.extrema, source.extrema);
            entry.sum += source.sum;
            entry.count += source.count;
            return;
        }
    }
}

fn nameOf(entry: *const Entry) []const u8 {
    return entry.name_ptr[0..entry.name_len];
}

fn lessThanName(_: void, a: *const Entry, b: *const Entry) bool {
    return std.mem.order(u8, nameOf(a), nameOf(b)) == .lt;
}

fn printResults(arena: std.mem.Allocator, totals: []const Entry) !void {
    var sorted: [station_count_max]*const Entry = undefined;
    var station_count: usize = 0;
    for (totals) |*entry| {
        if (entry.name_len == 0) continue;
        if (station_count == station_count_max) return error.TooManyStations;
        sorted[station_count] = entry;
        station_count += 1;
    }
    std.mem.sort(*const Entry, sorted[0..station_count], {}, lessThanName);

    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    for (sorted[0..station_count], 0..) |entry, idx| {
        // Go: float64(Sum/10) / float64(Count), where Sum/10 truncates toward zero.
        const mean = @as(f64, @floatFromInt(@divTrunc(entry.sum, 10))) /
            @as(f64, @floatFromInt(entry.count));
        const min = @as(f64, @floatFromInt(entry.extrema[0])) / 10;
        const max = @as(f64, @floatFromInt(-entry.extrema[1])) / 10;
        try out.print(arena, "{s}={d:.1}/{d:.1}/{d:.1}", .{ nameOf(entry), min, mean, max });
        if (idx < station_count - 1) try out.appendSlice(arena, ", ");
    }
    try out.appendSlice(arena, "}\n");
    var rest: []const u8 = out.items;
    while (rest.len > 0) {
        const written = std.c.write(std.c.STDOUT_FILENO, rest.ptr, rest.len);
        if (written <= 0) return error.WriteFailed;
        rest = rest[@intCast(written)..];
    }
}
