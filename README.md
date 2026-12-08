# 1brc-zig

Zig implementations for the [One Billion Row Challenge (1BRC)](https://github.com/gunnarmorling/1brc), built with Zig 0.17.1 and verified byte-identical to both the upstream Java reference and [1brc-go](https://github.com/duanebester/1brc-go) on the standard 1B-row dataset.

## Binaries

`zig build -Doptimize=ReleaseFast` builds three executables under `zig-out/bin/`:

- `1brc-zig` (`src/main.zig`): faithful port of `1brc-go`'s `advanced.ParallelMmap` (whole-file `mmap`, per-worker FNV-1a linear-probing table).
- `1brc-zig-fast-pread` (`src/fast.zig`, `use_pread = true`): optimized multi-cursor parser reading segments into per-worker buffers via `pread` from a shared atomic cursor.
- `1brc-zig-fast` (`src/fast.zig`, `use_pread = false`): same parser reading directly from `mmap`.

## Usage

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/1brc-zig-fast-pread [path/to/measurements.txt] [workers]
```

Both arguments are optional; `path` defaults to `../1brc/measurements.txt` and `workers` defaults to all logical CPUs.

### Build options

The fast builds choose architecture-tuned defaults and allow overriding them at build time:

| Option | Default (`x86_64`) | Default (`aarch64` / other) | Description |
|---|---:|---:|---|
| `-Dsegment-kib` | `256` | `2048` | Segment size in KiB claimed per atomic increment |
| `-Dlanes` | `3` | `6` | Independent cursors interleaved per segment |
| `-Dfast-scan` | `true` | `false` | Bool-vector bitmask + mask table for `;` scan (`vpcmpeqb` + `tzcnt` + `vpand` on x86-64) |
| `-Dcpu-probe` | `false` | `false` | Build `1brc-zig-probe` (macOS CPU sampling on `src/main.zig`) |

## Benchmarks (1B rows, warm page cache, launch-to-exit)

Measured on AMD Ryzen AI 9 HX 370 (Beelink SER9, Linux 7.0, 12 cores / 24 threads: 4 Zen 5 + 8 Zen 5c, 13.8 GB file 100% resident in page cache), 10 interleaved runs per variant:

| Binary | Workers | Median wall | Min wall | Median CPU (user / sys) |
|---|---:|---:|---:|---:|
| `1brc-zig-fast-pread` (`256 KiB`, 3 lanes, `fast-scan`) | 24 | **0.537 s** | 0.536 s | 12.49 s (10.45 / 2.05) |
| `1brc-zig-fast-pread` (`256 KiB`, 4 lanes, `fast-scan`) | 24 | 0.541 s | 0.539 s | 12.59 s (10.43 / 2.18) |
| `1brc-zig-fast-pread` (`256 KiB`, 3 lanes, `fast-scan`) | 12 (`0-11`) | 0.580 s | 0.579 s | 6.87 s (5.44 / 1.42) |
| `1brc-zig-fast-pread` (`2 MiB`, 6 lanes, baseline) | 12 (`0-11`) | 0.659 s | 0.656 s | 7.78 s (6.63 / 1.15) |
| `1brc-zig-fast-pread` (`2 MiB`, 6 lanes, baseline) | 24 | 0.738 s | 0.709 s | 17.00 s (14.18 / 2.82) |
| `1brc-zig` (Go port) | 24 | 1.612 s | 1.601 s | 31.72 s (31.12 / 0.60) |
