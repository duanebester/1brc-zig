//! Zig port of advanced.ParallelMmap from the Go implementation.
//!
//! The algorithm is kept the same so the comparison measures the languages, not two designs:
//! mmap the whole file, split it into one chunk per worker at line boundaries, hash each
//! station name with FNV-1a byte by byte (including the ';'), keep per-worker linear-probing
//! tables of 2^17 buckets, merge the tables, sort station names, and print with the Go
//! program's formatting, including its mean of `float(sum / 10) / count` with integer
//! truncation of `sum / 10`.

const std = @import("std");
const build_options = @import("build_options");

const offset64: u64 = 14695981039346656037;
const prime64: u64 = 1099511628211;
const bucket_count: usize = 1 << 17;
const worker_count_max: usize = 64;
const cpu_count_max: usize = 64;

/// Station count the sorted output can hold; 1BRC allows at most 10,000 stations.
const station_count_max: usize = 10_000;

const Measurement = struct {
    min: i64,
    max: i64,
    sum: i64,
    count: i64,
};

const Item = struct {
    key: ?[]const u8,
    hash: u64,
    stat: Measurement,
};

const Chunk = struct {
    start: usize,
    end: usize, // Inclusive, like the Go version.
};

const Worker = struct {
    items: []Item,
    cpu_samples: [cpu_count_max]u64,
};

extern "c" fn pthread_cpu_number_np(cpu_number_out: *usize) c_int;

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try init.args.toSlice(arena);
    const path: [:0]const u8 = if (args.len > 1) args[1] else "../1brc/measurements.txt";
    const cpu_count = try std.Thread.getCpuCount();
    const worker_count: usize = if (args.len > 2)
        try std.fmt.parseInt(usize, args[2], 10)
    else
        cpu_count;
    std.debug.assert(worker_count >= 1);
    std.debug.assert(worker_count <= worker_count_max);

    const data = try mapFile(path);
    defer _ = std.c.munmap(@ptrCast(@alignCast(@constCast(data.ptr))), data.len);

    var chunks: [worker_count_max]Chunk = undefined;
    const chunk_count = splitMem(data, chunks[0..worker_count]);

    var workers: [worker_count_max]Worker = undefined;
    var threads: [worker_count_max]std.Thread = undefined;
    for (0..chunk_count) |i| {
        workers[i].items = try std.heap.page_allocator.alloc(Item, bucket_count);
        @memset(workers[i].items, .{ .key = null, .hash = 0, .stat = undefined });
        workers[i].cpu_samples = @splat(0);
        threads[i] = try std.Thread.spawn(.{}, readMemChunk, .{ data, chunks[i], &workers[i] });
    }
    for (threads[0..chunk_count]) |thread| thread.join();

    const totals = try arena.alloc(Item, bucket_count);
    @memset(totals, .{ .key = null, .hash = 0, .stat = undefined });
    for (workers[0..chunk_count]) |*worker| {
        for (worker.items) |*item| {
            if (item.key) |key| mergeItem(totals, key, item.hash, item.stat);
        }
    }

    if (build_options.cpu_probe) reportCpuSamples(workers[0..chunk_count], totals);
    try printResults(arena, totals);
}

fn mapFile(path: [:0]const u8) ![]const u8 {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);

    // std.c.fstat is void on Linux in Zig 0.17.1; lseek to the end works on macOS and Linux.
    const end_offset = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end_offset < 0) return error.StatFailed;
    const size: usize = @intCast(end_offset);
    if (size == 0) return error.EmptyFile;

    const address = std.c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (address == std.c.MAP_FAILED) return error.MapFailed;
    const bytes: [*]const u8 = @ptrCast(address);
    return bytes[0..size];
}

/// Same boundaries as the Go splitMem: from each nominal split, scan forward to the next
/// newline with no fixed window, end the chunk on it, and start the next chunk after it.
/// Returns the number of chunks, which is below chunks.len when there are fewer lines.
fn splitMem(data: []const u8, chunks: []Chunk) usize {
    const total = data.len;
    const n = chunks.len;
    const chunk_size = total / n;
    var count: usize = 0;
    var start: usize = 0;
    var i: usize = 1;
    while (i <= n and start < total) : (i += 1) {
        var end = total - 1;
        if (i < n) {
            const split = @max(i * chunk_size, start);
            if (std.mem.indexOfScalar(u8, data[split..], '\n')) |offset| end = split + offset;
        }
        chunks[count] = .{ .start = start, .end = end };
        count += 1;
        start = end + 1;
    }
    return count;
}

fn readMemChunk(data: []const u8, chunk: Chunk, worker: *Worker) void {
    const items = worker.items;
    var prev = chunk.start;
    var hash: u64 = offset64;
    var rows: u64 = 0;
    var i = chunk.start;
    while (i <= chunk.end) : (i += 1) {
        hash ^= data[i]; // FNV-1a is XOR then multiply.
        hash *%= prime64;
        if (data[i] != ';') continue;

        const station = data[prev..i];
        i += 1;
        var temperature: i64 = 0;
        var negative = false;
        while (data[i] != '\n') : (i += 1) {
            const ch = data[i];
            if (ch == '.') continue;
            if (ch == '-') {
                negative = true;
                continue;
            }
            const digit = ch -% '0';
            if (digit > 9) @panic("Invalid character");
            temperature = temperature * 10 + digit;
        }
        if (negative) temperature = -temperature;

        addSample(items, station, hash, temperature);
        prev = i + 1;
        hash = offset64;

        if (build_options.cpu_probe) {
            rows += 1;
            if (rows & ((1 << 16) - 1) == 0) sampleCpu(worker);
        }
    }
}

fn addSample(items: []Item, station: []const u8, hash: u64, temperature: i64) void {
    var index: usize = @intCast(hash & (bucket_count - 1));
    while (true) {
        const item = &items[index];
        if (item.key) |key| {
            if (std.mem.eql(u8, key, station)) {
                item.stat.min = @min(item.stat.min, temperature);
                item.stat.max = @max(item.stat.max, temperature);
                item.stat.sum += temperature;
                item.stat.count += 1;
                return;
            }
        } else {
            item.* = .{
                .key = station,
                .hash = hash,
                .stat = .{ .min = temperature, .max = temperature, .sum = temperature, .count = 1 },
            };
            return;
        }
        index += 1;
        if (index >= bucket_count) index = 0;
    }
}

fn mergeItem(totals: []Item, station: []const u8, hash: u64, stat: Measurement) void {
    var index: usize = @intCast(hash & (bucket_count - 1));
    while (true) {
        const item = &totals[index];
        if (item.key) |key| {
            if (std.mem.eql(u8, key, station)) {
                item.stat.min = @min(item.stat.min, stat.min);
                item.stat.max = @max(item.stat.max, stat.max);
                item.stat.sum += stat.sum;
                item.stat.count += stat.count;
                return;
            }
        } else {
            item.* = .{ .key = station, .hash = hash, .stat = stat };
            return;
        }
        index += 1;
        if (index >= bucket_count) index = 0;
    }
}

fn lessThanKey(_: void, a: *const Item, b: *const Item) bool {
    return std.mem.order(u8, a.key.?, b.key.?) == .lt;
}

fn printResults(arena: std.mem.Allocator, totals: []const Item) !void {
    var sorted: [station_count_max]*const Item = undefined;
    var station_count: usize = 0;
    for (totals) |*item| {
        if (item.key == null) continue;
        if (station_count == station_count_max) return error.TooManyStations;
        sorted[station_count] = item;
        station_count += 1;
    }
    std.mem.sort(*const Item, sorted[0..station_count], {}, lessThanKey);

    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    for (sorted[0..station_count], 0..) |item, idx| {
        const s = item.stat;
        // Go: float64(Sum/10) / float64(Count), where Sum/10 truncates toward zero.
        const mean = @as(f64, @floatFromInt(@divTrunc(s.sum, 10))) /
            @as(f64, @floatFromInt(s.count));
        const min = @as(f64, @floatFromInt(s.min)) / 10;
        const max = @as(f64, @floatFromInt(s.max)) / 10;
        try out.print(arena, "{s}={d:.1}/{d:.1}/{d:.1}", .{ item.key.?, min, mean, max });
        if (idx < station_count - 1) try out.appendSlice(arena, ", ");
    }
    try out.appendSlice(arena, "}\n");
    try writeAll(std.c.STDOUT_FILENO, out.items);
}

fn writeAll(fd: std.c.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const written = std.c.write(fd, rest.ptr, rest.len);
        if (written <= 0) return error.WriteFailed;
        rest = rest[@intCast(written)..];
    }
}

fn sampleCpu(worker: *Worker) void {
    var cpu: usize = 0;
    if (pthread_cpu_number_np(&cpu) != 0) return;
    if (cpu < cpu_count_max) worker.cpu_samples[cpu] += 1;
}

/// Prints, for each CPU number, how many samples workers observed running there. On this
/// M2 Max, ioreg reports logical CPUs 0-3 as the E cluster and 4-11 as P clusters.
/// It also prints the total row and station counts, which verifies the input's row count.
fn reportCpuSamples(workers: []const Worker, stations: []const Item) void {
    var totals: [cpu_count_max]u64 = @splat(0);
    for (workers) |worker| {
        for (worker.cpu_samples, 0..) |count, cpu| totals[cpu] += count;
    }
    var rows: i64 = 0;
    var station_count: u64 = 0;
    for (stations) |item| {
        if (item.key == null) continue;
        rows += item.stat.count;
        station_count += 1;
    }
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("rows={d} stations={d}\n", .{ rows, station_count }) catch return;
    writer.writeAll("cpu_samples") catch return;
    for (totals, 0..) |count, cpu| {
        if (count > 0) writer.print(" cpu{d}={d}", .{ cpu, count }) catch return;
    }
    writer.writeAll("\n") catch return;
    writeAll(std.c.STDERR_FILENO, writer.buffered()) catch {};
}
