const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_x86_64 = target.result.cpu.arch == .x86_64;

    const cpu_probe = b.option(
        bool,
        "cpu-probe",
        "Sample worker CPU numbers with pthread_cpu_number_np and print them to stderr",
    ) orelse false;
    const segment_kib = b.option(
        usize,
        "segment-kib",
        "Segment size in KiB for fast builds (default: 256 on x86_64, 2048 otherwise)",
    ) orelse (if (is_x86_64) @as(usize, 256) else 2048);
    const lane_count = b.option(
        usize,
        "lanes",
        "Independent cursors per segment (default: 3 on x86_64, 6 otherwise)",
    ) orelse (if (is_x86_64) @as(usize, 3) else 6);
    const fast_scan = b.option(
        bool,
        "fast-scan",
        "Use bool-vector bitmask + mask table for ';' scan (default: true on x86_64)",
    ) orelse is_x86_64;

    const options = b.addOptions();
    options.addOption(bool, "cpu_probe", cpu_probe);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = if (cpu_probe) "1brc-zig-probe" else "1brc-zig",
        .root_module = module,
    });
    b.installArtifact(exe);

    // The fast solution in two I/O variants that share all parsing code.
    for ([_]bool{ false, true }) |use_pread| {
        const fast_options = b.addOptions();
        fast_options.addOption(bool, "use_pread", use_pread);
        fast_options.addOption(usize, "segment_kib", segment_kib);
        fast_options.addOption(usize, "lane_count", lane_count);
        fast_options.addOption(bool, "fast_scan", fast_scan);
        const fast_module = b.createModule(.{
            .root_source_file = b.path("src/fast.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        fast_module.addOptions("build_options", fast_options);
        b.installArtifact(b.addExecutable(.{
            .name = if (use_pread) "1brc-zig-fast-pread" else "1brc-zig-fast",
            .root_module = fast_module,
        }));
    }
}
