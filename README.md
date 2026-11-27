# zipd — safe high-level D compressor (DEFLATE, Zstandard & ZPH)

`zipd` is a 100% `@safe` D implementation of high-performance lossless compression
codecs (RFC 1951 DEFLATE / gzip and RFC 8878 Zstandard / `.zst`), plus ZPH
(`.zph`), an experimental format of this project, built with
`-preview=dip1000` and BSL-1.0 licensed. It lives in this repository's dub workspace.

The only `@trusted` code in the project is confined to a single shim
module (`zipd.compressor.unsafe`) that wraps Phobos I/O. CI enforces
this with a `grep` check.

## Status

- **Phase 1 — store-only DEFLATE in gzip**: complete.
- **Phase 2 — full DEFLATE codec (BTYPE 00 / 01 / 10)**: **complete**.
  - Decoder: stored, fixed-Huffman, dynamic-Huffman blocks; multi-member
    gzip streams; CRC32 + ISIZE validation.
  - Encoder: LZ77 hash-chain matcher + fixed-Huffman block emission.
    Default mode is `deflate`; level 1..9 controls the match-chain depth.
  - Round-trips with `gzip(1)`/`gunzip(1)` both ways on text and binary
    inputs, including a 1 MiB redundant-text case that compresses to
    under 1% of input size.
- **Phase 3 — multicore concatenated frames (gzip & ZSTD)**: **complete**.
  - Multi-threaded chunk scheduler with bounded worker queue and deterministic
    member concatenation.
  - Worker scratch context recycling across chunks to eliminate heap churn.
- **Phase 4 & ZSTD — full RFC 8878 codec & high-performance polish**: **complete**.
  - Decoder: compressed/raw/RLE blocks, FSE state machines, 1/4-stream Huffman
    literals, repeat offset history, sequence execution.
  - Encoder: LZ77 matcher with 3-repeat offset history, predefined, RLE, dynamic
    and repeated FSE tables, Huffman and treeless literals, adaptive block
    splitting, zstd's level parameters and row-based match finder,
    multi-threaded frame concatenation.
  - High-performance tuning with zero-allocation worker loops, branchless sequence
    code tables, batch bit flushing, and custom GC integration ([`symgc`](https://github.com/leotada/symgc)).
  - Supports `--codec zstd`, `.zst` auto-detection, `--level 1..9`, `--threads N`,
    and full bidirectional interoperability with stock `zstd` / `unzstd`.
- **ZPH (`zipd` hybrid format, v1/v2)**: ZPH v2 encoder (`BCJ`/`Delta`, 4-state Forward-LSB tANS, local binary tree / 2-stage RMF, optimal DP, intra-frame Sync Groups + `SIDX` MT), v1+v2 decoder, CLI. See [ZPH](#zph-native-hybrid-format-v2), [`ZPH.md`](ZPH.md), [`ZPH_V2_SPEC.md`](ZPH_V2_SPEC.md), and [`ZPH_FORMAT.md`](ZPH_FORMAT.md).

## Zstandard baseline

The ZSTD codec is **not a port of any libzstd release**. It was written in D
from **RFC 8878** (see `ZSTD_IMPLEMENTATION_PLAN.md`), so no libzstd version
number applies to the code itself.

| Item | Baseline |
| :--- | :--- |
| Specification | RFC 8878 |
| Equivalent upstream format document | `zstd_compression_format.md` **0.3.7** (2020-12-09), which upstream lists as "matching RFC8878" |
| libzstd releases that shipped 0.3.7 | **v1.4.7** through **v1.5.4** |
| Logic modelled on the reference implementation | FSE accuracy-log heuristic, FSE compression-table construction, padded reads at the end of FSE-coded Huffman weights |
| Interop suite last run against | `zstd` **1.5.7** (2026-11-25) |
| Newest upstream release reviewed | **v1.6.0** (format document 0.4.5, reviewed 2026-11-25) |

Dictionaries, legacy formats (v0.x), magicless frames, long-distance matching
and the streaming, sequence-producer and superblock APIs are not implemented,
so upstream fixes in those areas do not apply.

### Conformance with format document 0.4.5

All 4 valid v1.6.0 golden files decode and all 3 invalid ones are rejected.
The decoder enforces the rules that were clarified after RFC 8878:

- No bytes may follow a sequences section with zero sequences.
- A block regenerates at most `min(Window_Size, 128 KiB)` bytes.
- A Huffman tree needs at least two symbols of weight 1.
- 4-stream literals regenerate at least 6 bytes.

The decoder is stricter than libzstd 1.5.7 on some malformed inputs
(entropy streams that are over-read or left partly unread). In differential
fuzzing it accepted no input that libzstd rejected.

### Ideas adopted from newer zstd releases

| Change | Upstream origin |
| :--- | :--- |
| Output is never written through a symbolic link | v1.6.0 (#4906) |
| Blocks end early where the statistics of the data change | v1.5.7 block pre-splitter (own heuristic) |
| A frame of several blocks never starts with an RLE block | Decompressor errata for zstd 1.4.3 and older |
| Parameters per level and input size | `lib/compress/clevels.h` and `ZSTD_adjustCParams` (v1.6.0) |
| Row-based match finder for levels 5 to 9 | `zstd_lazy.c`, portable SWAR path (no SIMD) |

`Repeat_Mode` FSE tables and treeless literals are part of RFC 8878 itself and
are now emitted too. zstd's `fast`, `dfast` and binary-tree finders are not
ported: levels that use them run zipd's hash chain with the same table sizes.

## ZPH (native hybrid format, v2)

ZPH is a native format of this project (`zipd` is the only tool that reads and writes it). Its current encoder writes **ZPH v2** ([`ZPH_V2_SPEC.md`](ZPH_V2_SPEC.md)), while the decoder seamlessly reads both ZPH v1 ([`ZPH_FORMAT.md`](ZPH_FORMAT.md)) and ZPH v2 streams.

For a complete guide to the design, compression levels, filters, tANS engine, multi-threading, and benchmarks, see **[`ZPH.md`](ZPH.md)**.

Summary of ZPH v2 highlights:

- **256 MiB sliding window & rich LZ model:** `7` repeat offsets with RFC 8878-style `ll == 0` shift, LZMA-style `subFirst` literal delta, `subAll`, conditional `ML`/`OF` tables, `Align` nibbles, and up to `1 MiB` blocks.
- **Unified 4-state Forward-LSB tANS:** `probLog` `5..12` (LUT families bounded to `<= 16 KiB` for L1d cache), pre-baked `BatchO1` `ctxMap` transitions, and safe 64-bit forward `ExtraBits` + wildcopy `copyMatch`.
- **Bijective pre-filters:** `BCJ x86-64` (with cooldown & hash-sketch false-positive guard), `BCJ ARM64`, and `Delta-1/2/4/8` in pre-LZ space.
- **Deterministic multi-threading & `SIDX`:** Fixed **Sync Groups** (`syncPoint`) keep the full LZ window while enabling intra-frame parallel encode/decode that is **100% bit-identical (`1T == 16T`)**, paired with an `SIDX` seek index footer and a `--max-memory` decompression governor (default `2 GiB`).
- **Match finding & optimal parsing:** hash tables/chains (`L1..L3`), local binary tree + 1-pass optimal DP (`L4`), 2-stage compact deterministic RMF + 2-pass optimal DP (`L5..L9`), fast-bypass for incompressible blocks, and adaptive block splitting.

### Results (Official 100 MiB Benchmark)

Measured on [`tools/zph-v2-bench100.sh`](tools/zph-v2-bench100.sh) (`104,857,600 B` mixed corpus; AMD Ryzen 7 5700X, LDC 1.43 `-O3 -release -mcpu=native -preview=dip1000`; full table in [`tools/zph-v2-bench100.md`](tools/zph-v2-bench100.md); the `-L6` figures here and below predate the `L4..L9` retuning recorded in that file):

| Tool / Preset | Size | Ratio | Compress | Decompress / Verify (`test`) |
|---|---:|---:|---:|---:|
| **`ZPH v2 -L6` (auto 16m, 16T)** | **22,483,514 B** | **21.44%** | 9.89 MiB/s | Dec `571.1 MiB/s` · Test `906.6 MiB/s` |
| `xz -9` (LZMA2, 16T) | 22,562,296 B | 21.52% | 4.38 MiB/s | Dec `328.3 MiB/s` |
| `zstd -19` (16T) | 23,267,452 B | 22.19% | 4.20 MiB/s | Dec `1,100.6 MiB/s` |
| **`ZPH v2 -L3` (`1T / 16T`)** | **23,814,281 B** | **22.71%** | `52.86 / 206.35 MiB/s` | Dec `587.5 MiB/s` · Test `1,113.9 MiB/s` |
| **`ZPH v2 -L1` (`1T / 16T`)** | **24,493,355 B** | **23.36%** | `77.98 / 323.81 MiB/s` | Dec `616.4 MiB/s` · Test `1,133.1 MiB/s` |
| `zstd -3` (`1T / 16T`) | 25,599,789 B | 24.41% | `520.81 / 1,317.54 MiB/s` | Dec `1,420.1 MiB/s` |

```sh
zipd compress data.bin -o data.bin.zph            # .zph implies --codec zph
zipd compress data.bin --codec zph --level 3 -o data.zph
zipd decompress --max-memory 2G data.bin.zph -o data.bin
zipd info data.bin.zph
```

## Benchmarks: zipd vs Native C Tools (zstd, gzip, pigz)

Benchmark script: `tools/compare-benchmark.sh` (128 MB deterministic corpus, AMD Ryzen 7 5700X 8-Core / 16 Threads, Linux 6.17).

These tables predate the decoder, block-splitting and window changes described
above and have not been re-measured.

### 1. Multi-Threaded Compression (`-T auto` / `-T0`)

| Dataset | Compressor | Wall Time | Throughput | Compressed Size | Ratio | Verdict |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Mixed Logs** (128 MB) | **`zipd` (zstd, auto-T)** | **0.303s** | **422.4 MB/s** | **4.76 MB** | **3.72%** | 🏆 **20% smaller than system `zstd -3`** |
| | `zstd` (system, `-3 -T0`) | 0.088s | 1,454.5 MB/s | 5.97 MB | 4.67% | Base system default |
| | **`zipd` (gzip, auto-T)** | **0.110s** | **1,163.6 MB/s** | **13.62 MB** | **10.64%** | ⚡ **Faster than system `pigz`** |
| | `pigz` (system, auto-T) | 0.113s | 1,132.7 MB/s | 9.22 MB | 7.20% | System parallel gzip |
| **Compressible** (128 MB) | **`zipd` (zstd, auto-T)** | **0.119s** | **1,075.6 MB/s** | **0.02 MB** | **0.02%** | ⚡ **Within 2.2x of native `zstd`** |
| | `zstd` (system, `-3 -T0`) | 0.054s | 2,370.4 MB/s | 0.01 MB | 0.01% | System C/SIMD |
| | **`zipd` (gzip, auto-T)** | **0.071s** | **1,802.8 MB/s** | **1.25 MB** | **0.98%** | ⚡ **Faster than system `pigz`** |
| | `pigz` (system, auto-T) | 0.093s | 1,376.3 MB/s | 0.39 MB | 0.31% | System parallel gzip |

### 2. Single-Threaded Compression (`-T 1` vs `-T1`)

| Dataset | Compressor | Wall Time | Throughput | Compressed Size | Ratio | Verdict |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Mixed Logs** (128 MB) | **`zipd` (zstd, 1T, lvl 6)** | **1.426s** | **89.8 MB/s** | **4.38 MB** | **3.42%** | ⚡ **Within 1.9x of system `zstd -6`** |
| | `zstd` (system, `-6 -T1`) | 0.750s | 170.7 MB/s | 4.20 MB | 3.28% | System level 6 |
| | `zstd` (system, `-3 -T1`) | 0.180s | 711.1 MB/s | 5.97 MB | 4.67% | System level 3 (larger output) |
| **Compressible** (128 MB) | **`zipd` (zstd, 1T, lvl 6)** | **0.287s** | **446.0 MB/s** | **0.01 MB** | **0.01%** | ⚡ **50x speedup over baseline** |
| | `zstd` (system, `-6 -T1`) | 0.117s | 1,094.0 MB/s | 0.13 MB | 0.10% | System level 6 |

---

## Memory Safety Model (`@safe` & DIP1000)

Unlike standard C/C++ compression libraries (`zlib`, `libzstd`) that rely on raw unaligned pointers, unchecked buffer indexing, and unchecked memory math, **`zipd` is architected for strict memory safety without sacrificing throughput**:

- **100% `@safe` Core**: Every component of the codec pipelines — including the LZ77 matchers, FSE entropy encoders/decoders, Huffman bitstream writers, frame parsers, and multi-threaded worker schedulers — is marked `@safe`.
- **DIP1000 Scope Tracking**: Compiled with `-preview=dip1000` workspace-wide. Lifetimes of borrowed buffers and slices (`BitWriter`, `BitReader`, `ZstdBackBitWriter`, match contexts) are verified by the D compiler to guarantee zero escaping references, use-after-free, or dangling pointers.
- **Single Trusted Boundary**: Only one module (`zipd.compressor.unsafe`) contains `@trusted` code, strictly confined to standard Phobos file operations (`std.stdio.File.rawRead`/`rawWrite`), rename, and console writes. CI enforces this boundary with an automated `grep` check.
- **Safe Slice Operations**: Array bounds checking and slice semantics prevent buffer overflows and memory corruption vulnerabilities common in legacy compression tools.

---

## How We Achieve This Speed in Pure Safe D

Achieving near-native throughput in a 100% `@safe` language requires careful architectural choices to prevent GC pauses, eliminate heap allocation in hot paths, and maximize CPU cache utilization:

1. **Worker-Local Scratch Buffer Recycling (`ZstdEncContext`)**:
   - In multi-threaded mode, allocating hash tables, chain buffers, and sequence storage per chunk would generate hundreds of megabytes of garbage, triggering repeated stop-the-world collections.
   - `scheduler.d` maintains a persistent `ZstdEncContext` per worker thread. Buffers are allocated once upon worker startup and reused across all subsequent chunks. Resetting state between chunks is an $O(\text{chunk size})$ clear, reducing GC collections during 128 MB compression from 9 pauses down to near zero.
2. **Pluggable Concurrent GC Support ([`SteadyGC` / `symgc`](https://github.com/leotada/symgc))**:
   - `zipd` includes built-in support for the custom card-marking collector [`symgc` (`SteadyGC`)](https://github.com/leotada/symgc) using `gc:sdcq`. Under heavy concurrent workloads, card-table write barriers eliminate pause spikes and ensure background threads run uninterrupted.
3. **Algorithmic Match Finder Optimizations (`zstd_lz.d`)**:
   - **4-Byte Packed Prefix Filter**: A single 32-bit comparison (`pCur == pCandidate`) rejects non-matching hash-chain entries before entering match length evaluation.
   - **16-Byte Unrolled `commonLen`**: Compares 16-byte blocks per step to saturate memory bandwidth while staying strictly within `@safe` slice bounds.
   - **Early Exit on `niceLength` & `maxLen`**: Match search immediately terminates when finding matches $\ge 128$ bytes (`niceLength`) or hitting block limits, preventing redundant traversal through chain candidates.
   - **Adaptive Incompressible Skip-Stepping**: On repeated match misses, the search accelerates scanning (`pos += 1 + (misses >> 5)`), skipping useless dictionary updates on high-entropy data.
4. **Branchless Sequence Tables & Batched Bitstreams (`zstd_tables.d`, `zstd_bitstream.d`)**:
   - Sequence code translation (`llCode`, `mlCode`) replaces linear scan loops with static $O(1)$ lookup tables (`llCodeSmall[64]`, `mlCodeSmall[128]`) and CPU bit-scan intrinsics (`bsr`).
   - Reverse bitstream emission accumulates bits into a 64-bit register and flushes 32 bits (4 bytes) at once, cutting bit-shift and slice write overhead by 75%.
5. **LLVM Backend Optimization via LDC**:
   - When compiled with `ldc2 -O3 -release -mcpu=native -preview=dip1000`, LLVM performs autovectorization, aggressive loop unrolling, and optimal register allocation across the `@safe` D code.

## Build

You need an LDC toolchain with `dub`. The repository is validated
against LDC 1.26 inside a container (see "Container validation" below).

```sh
dub build :compress-cli --build=release
```

The resulting binary is `packages/compress-cli/zipd`.

## Run unit tests

```sh
dub test :compressor --config=unittest
```

## Container validation (preferred for this repo)

All checks — safety grep, unit tests, CLI build, and `gzip` interop —
run inside a single Podman service:

```sh
podman compose -f tests/compose.yml run --rm test-safe-d
```

## Deterministic benchmarking

For repeatable single-thread vs multi-thread comparisons, generate the
committed deterministic corpus and run the benchmark helper:

```sh
bash tools/benchmark.sh
```

The command prints the summary table to stdout and also saves the same
table as markdown in `tools/benchmark-results.md`.

Example: compare single-thread, four-thread, and auto-thread runs with
one warm-body pass per case:

```sh
BENCHMARK_THREADS="1 2 4 0" BENCHMARK_RUNS=1 bash tools/benchmark.sh
```

The helper creates three stable inputs under `tools/benchmark-data/`:

- `compressible-128m.txt`: redundant text, useful for peak compression throughput.
- `mixed-128m.log`: structured log-like text with moderate repetition.
- `lcg-64m.bin`: deterministic pseudo-random bytes for a harder-to-compress case.

Each run also writes a markdown report to
`tools/benchmark-results.md` by default.

The report starts with the run settings:

- `Host threads`: logical CPUs visible to the benchmark process.
- `Chunk size`: per-member input size used for multicore compression.
- `Runs per case`: how many timing samples were averaged.
- `Data dir`: source of the deterministic benchmark corpus.

The table columns are:

- `Dataset`: which deterministic input was compressed.
- `Threads`: worker count used for that row; `auto (0)` means the CLI chose the thread count automatically.
- `Avg time`: mean wall-clock time across all runs for that case.
- `Throughput`: average effective input throughput in MiB/s.
- `Output ratio`: compressed size divided by input size. Lower is better for compressibility, higher can happen on hard-to-compress inputs due to gzip/container overhead.

When reading the results, compare rows within the same dataset. Use
`Avg time` or `Throughput` to judge single-thread vs multi-thread speed,
and use `Output ratio` to see whether extra parallelism changed the
compressed size.

You can override `BENCHMARK_THREADS`, `BENCHMARK_RUNS`,
`BENCHMARK_CHUNK_SIZE`, `BENCHMARK_DATA_DIR`, or
`BENCHMARK_REPORT_MD` to change the run.

## Usage

```
zipd compress   <input> -o <output> [options]
zipd decompress <input> -o <output> [options]
zipd test       <input>
zipd info       <input>
```

### Options

| Option              | Meaning                                                            |
| ------------------- | ------------------------------------------------------------------ |
| `--level N`         | Level `1..9` (default `1` in CLI). Ignored with `--store`.       |
| `--codec NAME`      | `deflate`/`gzip` (default), `zstd` or `zph`; `.zst`/`.zph` outputs imply theirs. |
| `--threads N`       | Worker count `0..128`; `0` = auto (default).                       |
| `--chunk-size SIZE` | Independent frame/member size, e.g. `256k`, `4m`, `16m`; auto (`1 MiB` gzip/zstd, `4–64 MiB` ZPH), at most 1 GiB. |
| `--max-memory SIZE` | Multi-threaded decompression memory budget (default `2 GiB`, e.g. `512m`, `4G`). |
| `--store`           | Store without compressing.                                         |
| `--stdout`          | Write to stdout (mutually exclusive with `-o`).                    |
| `--force`           | Overwrite output if it already exists.                             |
| `--name`            | Store original file name in the gzip `FNAME` field.                |
| `-x, --extract`     | Extract a `.tar` stream into `-o <dir>` (default `.`).             |
| `--quiet`           | Only print errors.                                                 |
| `--verbose`         | Print settings and timing.                                         |

ZSTD levels take their window, hash and search sizes from zstd's own table, so
they never depend on the machine. For inputs above 256 KiB the window is 512 KiB
at level 1, 1 MiB at level 2, 2 MiB at levels 3 to 8 and 4 MiB at level 9;
smaller inputs use smaller tables. With several threads each chunk is an
independent frame, so the window never exceeds `--chunk-size`: use `--threads 1`
or a larger chunk size to benefit from long-distance matches.

With one thread, input above 256 MiB becomes several frames or members.

### Examples

Compress a file with default settings (gzip, level 1):

```sh
zipd compress notes.txt -o notes.txt.gz
```

Compress a directory directly (pure-D `@safe` USTAR `tar` streaming, no temp file):

```sh
zipd compress Unity -o Unity.tar.zph
```

Extract a compressed `.tar` archive directly into a directory:

```sh
zipd decompress Unity.tar.zph -x -o ./extracted
```

Decompress with `gunzip` to verify interop:

```sh
gunzip -k notes.txt.gz
```

Decompress a gzip file produced by `gzip(1)`:

```sh
zipd decompress archive.tar.gz -o archive.tar
```

Quick CRC + structural check without writing output:

```sh
zipd test archive.tar.gz
```

Inspect a gzip stream (member count, sizes, original name if any):

```sh
zipd info archive.tar.gz
```

Maximum-effort compression:

```sh
zipd compress big.log -o big.log.gz --level 9
```

Force store-only mode (useful for benchmarking I/O or for inputs that
do not compress):

```sh
zipd compress already.zip -o already.zip.gz --store
```

Stream to stdout:

```sh
zipd compress notes.txt --stdout > notes.txt.gz
```

### Choosing between ZSTD and ZPH

Measured on the 100 MiB mixed corpus (`104,857,600 B`, 16 threads, `ldc2 -O -release -mcpu=native`; historical tables in [`tools/zph-v2-bench100.md`](tools/zph-v2-bench100.md)):

- **Fast compression (`-L1`, CLI default):** `ZPH v2 -L1` reaches **`24.09%`** (`25,261,203 B`) at **`~633–775 MiB/s`** (16T) and **`~650–720 MiB/s`** decompression (`~1.67 GiB/s` `test`), beating `zstd -3` (`24.43%`, `25,613,811 B`) in ratio while staying ~50x faster than `xz -6` (`14.3 MiB/s`). Native `zstd -3` remains faster on raw throughput (`~1,250 MiB/s` 16T).
- **Balanced high-speed (`-L2`):** `ZPH v2 -L2` reaches **`23.17%`** (`24,291,014 B`) at **`~345 MiB/s`** (16T), beating `zstd -9` in both ratio (`23.19%`) and 16T compression speed (`~286 MiB/s`).
- **Maximum compression ratio (`-L6`):** `ZPH v2 -L6` achieves **`21.44%`**, beating both `zstd -19` (`22.19%`, `4.20 MiB/s`) and `xz -9` (`21.52%`, `4.38 MiB/s`) while compressing more than 2x faster (`9.89 MiB/s`, decompressing at `571.1 MiB/s`). Use `zipd compress <dir> -o <out>.tar.zph --level 6` when smallest output size matters.

## Output guarantees

- Atomic writes: output is staged in an exclusively created
  `<output>.<random>.tmp` and renamed on success; it is removed on failure.
  Symbolic links are replaced, never followed. Devices and pipes, and
  `--stdout`, are written directly, so a failure may leave partial output there.
- Unbounded output: decompression memory depends on the compressed input and
  the window size, not on the decompressed size.
- gzip-compatible: every member carries a valid CRC32 and ISIZE.
- Deterministic by default: no `MTIME`, no `FNAME`, no `OS` byte
  surprises unless `--name` is set.

## Safety model

- All public APIs and the CLI are `@safe nothrow @nogc`-friendly where
  feasible and use `Result!T` instead of exceptions.
- The single `@trusted` module wraps `std.stdio.File` reads/writes,
  rename, stdout/stderr writes, threading primitives and GC statistics.
- DIP1000 (`-preview=dip1000`) is enabled workspace-wide; borrowed
  buffers (`BitWriter`, `BitReader`) are `scope`-tracked.

## Layout

```
.
  dub.sdl                   # workspace
  packages/
    compressor/             # library: errors, settings, gzip, codec
    compress-cli/           # `zipd` executable
  tests/
    compose.yml             # Podman service for full validation
  ZPH.md                    # ZPH guide, levels, architecture & benchmarks
  ZPH_V2_SPEC.md            # ZPH v2 detailed specification (pt-BR)
  ZPH_FORMAT.md             # ZPH v1 format specification
  tools/
    interop-test.sh         # gzip <-> zipd round-trip matrix
    zph-benchmark.sh        # ZPH v1 vs zipd zstd, zstd(1) and xz(1)
    zph-v2-bench100.sh      # official 100 MiB ZPH v2 vs zstd/xz/7z benchmark
    zph-v2-bench100.md      # recorded 100 MiB benchmark results
```

In `packages/compressor/source/zipd/compressor/`, ZPH is implemented across:
- **ZPH v2:** `zph_v2_format.d` (frames, blocks, `SIDX`, `copyMatch`), `zph_v2_filters.d` (`BCJ`/`Delta`), `zph_tans.d` (4-state Forward-LSB tANS), `zph_table.d` (table normalization/coding), `zph_extrabits.d` (64-bit extra bits), `zph_v2_rmf.d` (2-stage deterministic RMF), `zph_v2_opt.d` (DP optimal parser, block splitter, bypass), `zph_v2_enc.d` (encoder & presets), `zph_v2_dec.d` (decoder & frame inspect), `zph_v2_mt.d` (Sync Group / `SIDX` MT + `maxMemory` governor), and `xxhash.d` (`XXH64`).
- **ZPH v1 & shared dispatch:** `zph_format.d`, `zph_ans.d`, `zph_match.d`, `zph_enc.d`, and `zph_dec.d`.
