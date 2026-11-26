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
- **ZPH — experimental hybrid format**: encoder, decoder, CLI. See
  [ZPH](#zph-experimental-hybrid-format) below and `ZPH_FORMAT.md`.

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

## ZPH (experimental hybrid format)

ZPH is a format of this project, not a standard: only zipd reads it, and
version 1 may still change. It keeps zstd's design (LZ sequences, tANS
tables sent per block and static within it) and adds what gives LZMA most
of its ratio, without LZMA's bit-adaptive range coder: sub-literals
(`L - byte[pos - rep0]`), several literal tables chosen by a cheap context,
four interleaved tANS states, four repeat offsets with one-byte rep0
matches, offset and length tables chosen by context, entropy-coded low
offset bits, and optimal parsing over a binary-tree match finder. The full
specification is `ZPH_FORMAT.md`.

```sh
zipd compress data.bin -o data.bin.zph            # .zph implies --codec zph
zipd compress data.bin --codec zph --level 9 --threads 1 --stdout > data.zph
zipd decompress data.bin.zph -o data.bin
zipd info data.bin.zph
```

Levels 1-3 use a hash chain (greedy and lazy), 4-9 the optimal parser;
6 is the default. Every frame carries an XXH64 of its content.

### Results

One thread, `tools/zph-benchmark.sh` on 40 MB of source code, binaries and
logs and 15 MB of mixed data (AMD Ryzen 7 5700X; zipd built with DMD 2.114.0,
`-O -release -inline`; LDC has not been measured). Compressed bytes:

| Input | zph -6 | zph -9 | zipd zstd -9 | zstd -19 | xz -6 | xz -9 |
|---|---:|---:|---:|---:|---:|---:|
| source, 40 MB | 4,720,488 | 4,588,023 | 5,445,933 | 4,671,087 | 4,545,264 | 4,456,220 |
| binaries, 40 MB | 5,565,691 | 5,440,422 | 6,812,317 | 5,897,968 | 4,999,880 | 4,995,936 |
| logs, 40 MB | 794,546 | 722,759 (`-7`: 688,404) | 1,008,509 | 926,161 | 669,012 | 601,376 |
| mixed, 15 MB | 7,015,362 | 6,955,993 | 7,212,914 | 7,044,825 | 6,897,800 | 6,898,468 |

Time for 40 MB of binaries:

| | zph -6 | zph -9 | zstd -19 | xz -6 |
|---|---:|---:|---:|---:|
| Compression | 26.0 s | 51.4 s | 13.8 s | 12.1 s |
| Decompression | 0.26 s | 0.29 s | 0.06 s | 0.22 s |

What this shows:

- At level 9 ZPH beats `zstd -19` on every input: 22% smaller on logs (26%
  at level 7), 8% on binaries, 1-2% on source and mixed data. It stays
  about 1% above `xz -6` on source and mixed data, 3% on logs (level 7)
  and 9% on binaries.
- Decompression runs at 150-330 MB/s, 10-40% slower than zipd's own zstd
  decoder. The gap to `zstd(1)` is mostly that of the decoder
  implementation (portable `@safe` D, no SIMD). It is close to `xz` on
  source and binaries and two to three times slower on logs.
- Compression is slow: 2-4 times slower than `xz -6` (10 times at level 9
  on logs). Match finding takes about 55% of the time and the optimal
  parser 25%.
- Level 9 is the best on source, binaries and mixed data, but on logs
  level 7 is about 5% smaller: past a match length of 64 the parser
  settles into worse parses there.

With several threads each chunk is an independent frame, so the window
never exceeds `--chunk-size`. With the default 1 MiB chunks, 40 MB of
binaries come out 3% larger than with `--threads 1`; `--chunk-size 16m`
keeps the threads and loses nothing.

Not implemented yet: a radix match finder, BCJ/delta filters for
executables, and reuse of tables across blocks.

> **Update (ZPH v2):** `ZPH_V2_SPEC.md` is now implemented (4-state Forward-LSB tANS, bijective BCJ/Delta filters, table reuse, 2-stage deterministic RMF, intra-frame Sync Groups, and `SIDX` MT). See the official 100 MiB benchmark scenario in [`tools/zph-v2-bench100.sh`](tools/zph-v2-bench100.sh) and [`tools/zph-v2-bench100.md`](tools/zph-v2-bench100.md).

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
| `--level N`         | Level `1..9` (default `6` gzip and zph, `3` zstd). Ignored with `--store`. |
| `--codec NAME`      | `deflate`/`gzip` (default), `zstd` or `zph`; `.zst`/`.zph` outputs imply theirs. |
| `--threads N`       | Worker count `0..128`; `0` = auto (default).                       |
| `--chunk-size SIZE` | Independent block size, e.g. `256k`, `1MiB`; at most 1 GiB.        |
| `--store`           | Store without compressing.                                         |
| `--stdout`          | Write to stdout (mutually exclusive with `-o`).                    |
| `--force`           | Overwrite output if it already exists.                             |
| `--name`            | Store original file name in the gzip `FNAME` field.                |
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

Compress a file with default settings (gzip, level 6):

```sh
zipd compress notes.txt -o notes.txt.gz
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
  ZPH_FORMAT.md             # ZPH format specification
  tools/
    interop-test.sh         # gzip <-> zipd round-trip matrix
    zph-benchmark.sh        # ZPH vs zipd zstd, zstd(1) and xz(1)
```

The ZPH codec is `zph_format.d` (codes, varints), `zph_ans.d` (tANS tables
and prices), `zph_match.d` (hash chain and binary tree), `zph_enc.d` and
`zph_dec.d` in `packages/compressor/source/zipd/compressor/`.
