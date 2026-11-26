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
| **ZPH v2 `-L6` (auto 16m, 16T)** | **22,584,330 B** | **21.54%** | 6.27 MiB/s | 1T: 385.8 / 16T: 469.7 MiB/s | 1T: 448.0 / 16T: **929.3** MiB/s |
| **ZPH v2 `-L6` (`--chunk-size 16m`, 16T)** | **22,584,330 B** | **21.54%** | 6.63 MiB/s | 1T: 382.2 / 16T: **498.0** MiB/s | 1T: 448.2 / 16T: **944.1** MiB/s |
| **`xz -9` (LZMA2, 16T)** | 22,561,344 B | 21.52% | 3.76 MiB/s | 1T: 255.2 / 16T: 258.1 MiB/s | 16T: 279.8 MiB/s |
| **`7z -mx=9` (LZMA2, MT)** | 22,564,718 B | 21.52% | 6.63 MiB/s | — | MT: 296.4 MiB/s |
| **`xz -6` (LZMA2, 16T)** | 22,642,192 B | 21.59% | 13.09 MiB/s | 1T: 294.9 / 16T: 494.4 MiB/s | 16T: 542.9 MiB/s |
| **`7z -mx=6` (MT)** | 22,782,942 B | 21.73% | 11.00 MiB/s | — | MT: 282.0 MiB/s |
| **`zstd -19` (16T)** | 23,266,238 B | 22.19% | 3.63 MiB/s | 1,080.8 MiB/s | 1,301.3 MiB/s |
| **ZPH v2 `-L3` (1T / 16T)** | 23,813,027 B | 22.71% | 44.18 / **156.90** MiB/s | 1T: 381.3 / 16T: 519.0 MiB/s | 1T: 438.5 / 16T: **1,042.7** MiB/s |
| **ZPH v2 `-L1` (1T / 16T)** | 24,473,822 B | 23.34% | 70.47 / **262.48** MiB/s | 1T: 367.3 / 16T: **550.2** MiB/s | 1T: 447.7 / 16T: **1,102.8** MiB/s |
| **`zstd -9` (16T)** | 24,299,094 B | 23.17% | 265.45 MiB/s | 1,283.5 MiB/s | 1,556.2 MiB/s |
| **`zstd -3` (1T / 16T)** | 25,598,140 B | 24.41% | 549.70 / 1,079.20 MiB/s | 1T: 1,272.7 / 16T: 1,387.3 MiB/s | 16T: 1,840.4 MiB/s |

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
