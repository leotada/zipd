# Official 100 MiB ZPH v2 Benchmark Scenario

- **Script:** [`tools/zph-v2-bench100.sh`](zph-v2-bench100.sh)
- **Corpus:** `100.00 MiB` (`104,857,600` bytes) mixed workload:
  - `35 MiB` structured logs (`tools/benchmark-data/mixed-128m.log`)
  - `30 MiB` real x86-64 ELF binaries (`/usr/bin/*`)
  - `20 MiB` D source, specification, C headers & text
  - `15 MiB` incompressible data (`tools/benchmark-data/lcg-64m.bin`)
- **Reference build:** `zipd` compiled with **LDC 1.43** (`-O3 -release -mcpu=native -preview=dip1000`), 16 threads.

## Current Optimized Results (16 Threads, post Fases 1–3)

| Compressor / Mode | Output Size | Ratio | Compression | Decompression (file) | `test` / `/dev/null` |
|---|---:|---:|---:|---:|---:|
| **ZPH v2 `-L6` (auto 16m, 16T)** | **22,483,514 B** | **21.44%** | **9.89 MiB/s** | 1T: 391.6 / 16T: **571.1** MiB/s | 1T: 468.1 / 16T: **906.6** MiB/s |
| **ZPH v2 `-L6` (`--chunk-size 16m`, 16T)** | **22,483,514 B** | **21.44%** | **10.02 MiB/s** | 1T: 382.8 / 16T: 544.9 MiB/s | 1T: 448.5 / 16T: **987.3** MiB/s |
| **`xz -9` (LZMA2, 16T)** | 22,562,296 B | 21.52% | 4.38 MiB/s | 1T: 303.5 / 16T: 328.3 MiB/s | 16T: 346.4 MiB/s |
| **`7z -mx=9` (LZMA2, MT)** | 22,565,832 B | 21.52% | 7.56 MiB/s | — | MT: 301.8 MiB/s |
| **`xz -6` (LZMA2, 16T)** | 22,643,284 B | 21.59% | 14.31 MiB/s | 1T: 309.3 / 16T: 482.2 MiB/s | 16T: 558.2 MiB/s |
| **`7z -mx=6` (MT)** | 22,784,102 B | 21.73% | 12.56 MiB/s | — | MT: 300.1 MiB/s |
| **`zstd -19` (16T)** | 23,267,452 B | 22.19% | 4.20 MiB/s | 1,100.6 MiB/s | 1,434.5 MiB/s |
| **ZPH v2 `-L3` (1T / 16T)** | 23,814,281 B | 22.71% | 52.86 / **206.35** MiB/s | 1T: 388.7 / 16T: 587.5 MiB/s | 1T: 447.1 / 16T: **1,113.9** MiB/s |
| **ZPH v2 `-L1` (1T / 16T)** | 24,493,355 B | 23.36% | 77.98 / **323.81** MiB/s | 1T: 378.8 / 16T: **616.4** MiB/s | 1T: 460.6 / 16T: **1,133.1** MiB/s |
| **`zstd -9` (16T)** | 24,300,182 B | 23.17% | 298.33 MiB/s | 1,384.5 MiB/s | 1,847.1 MiB/s |
| **`zstd -3` (1T / 16T)** | 25,599,789 B | 24.41% | 520.81 / 1,317.54 MiB/s | 1T: 1,354.9 / 16T: 1,420.1 MiB/s | 16T: 1,748.1 MiB/s |

## Historical Baseline Results (Pre-Optimization, 16 Threads)

| Compressor / Mode | Output Size | Ratio | Compression | Decompression (file) | `test` / `/dev/null` |
|---|---:|---:|---:|---:|---:|
| **ZPH v2 `-L6` (auto 64m, 16T)** | **22,533,449 B** | **21.49%** | 3.79 MiB/s | 1T: 297.6 / 16T: 294.0 MiB/s | 1T: 337.6 / 16T: 371.2 MiB/s |
| **ZPH v2 `-L6` (`--chunk-size 16m`, 16T)** | 22,574,057 B | 21.53% | 5.50 MiB/s | 1T: 321.6 / 16T: **432.1** MiB/s | 1T: 361.1 / 16T: **604.8** MiB/s |
| **`xz -9` (LZMA2, 16T)** | 22,559,308 B | 21.51% | 3.86 MiB/s | 1T: 286.8 / 16T: 308.1 MiB/s | 16T: 321.7 MiB/s |
| **`7z -mx=9` (LZMA2, MT)** | 22,562,745 B | 21.52% | 7.64 MiB/s | — | MT: 283.2 MiB/s |
| **`xz -6` (LZMA2, 16T)** | 22,640,224 B | 21.59% | 13.97 MiB/s | 1T: 293.4 / 16T: 581.1 MiB/s | 16T: 650.3 MiB/s |
| **`7z -mx=6` (LZMA2, MT)** | 22,780,702 B | 21.73% | 12.41 MiB/s | — | MT: 294.2 MiB/s |
| **`zstd -19` (16T)** | 23,264,635 B | 22.19% | 3.68 MiB/s | 1,132.5 MiB/s | 1,503.8 MiB/s |
| **ZPH v2 `-L3` (1T / 16T)** | 23,723,958 B | 22.62% | 49.15 / **151.54** MiB/s | 1T: 332.7 / 16T: 347.5 MiB/s | 1T: 400.1 / 16T: 471.4 MiB/s |
| **ZPH v2 `-L1` (1T / 16T)** | 24,208,132 B | 23.09% | 76.63 / **256.37** MiB/s | 1T: 343.1 / 16T: 371.0 MiB/s | 1T: 435.6 / 16T: 494.6 MiB/s |
| **`zstd -9` (16T)** | 24,296,816 B | 23.17% | 263.66 MiB/s | 1,352.3 MiB/s | 1,847.1 MiB/s |
| **`zstd -3` (1T / 16T)** | 25,595,309 B | 24.41% | 491.16 / 1,298.95 MiB/s | 1T: 1,322.3 / 16T: 1,406.3 MiB/s | 16T: 1,803.3 MiB/s |

## L4–L9 retuning (2026-11-27)

AMD Ryzen 7 5700X, LDC 1.43 release, 8 threads. "Before" is commit `355000d`. L1–L3 produce identical output. Decompression is unchanged.

`mixed-128m.log` (128 MiB):

| Level | Size before | Size after | Compress before | Compress after |
|---:|---:|---:|---:|---:|
| 4 | 2,793,681 B | 2,852,718 B (+2.1%) | 7.8 MiB/s | 45 MiB/s |
| 5 | 2,875,953 B | 2,116,292 B (-26.4%) | 4.1 MiB/s | 11.0 MiB/s |
| 6 | 2,244,148 B | 2,097,575 B (-6.5%) | 7.1 MiB/s | 10.5 MiB/s |
| 7 | 2,777,380 B | 2,096,967 B (-24.5%) | 3.8 MiB/s | 9.1 MiB/s |
| 8 | 2,767,468 B | 2,094,516 B (-24.3%) | 3.8 MiB/s | 9.1 MiB/s |
| 9 | 2,590,689 B | 1,882,485 B (-27.3%) | - | 7.2 MiB/s |

100 MiB mixed corpus:

| Level | Size before | Size after |
|---:|---:|---:|
| 4 | 22,819,216 B | 22,978,025 B (+0.7%) |
| 5 | 22,653,250 B | 22,477,166 B (-0.8%) |
| 6 | 22,495,231 B | 22,459,540 B (-0.2%) |
| 7 | 22,598,569 B | 22,446,201 B (-0.7%) |
| 8 | 22,595,003 B | 22,429,898 B (-0.7%) |
| 9 | 22,532,244 B | 22,333,716 B (-0.9%) |

On 30 MiB of ELF binaries and 20 MiB of text, L5–L9 sizes move by under 1% in either direction. Per-level runs: `tools/zph-levels-bench.sh`.
