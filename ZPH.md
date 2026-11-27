# ZPH Compression Format & Codec

**ZPH** is `zipd`'s native hybrid lossless compression format and codec. It pairs a Zstandard-inspired match/sequence architecture with LZMA-style literal separation and pre-filters, unified **4-state interleaved Forward-LSB tANS** entropy coding, and **deterministic intra-frame and inter-frame parallelism** written in `@safe` D (`-preview=dip1000`).

> **Only `zipd` reads and writes ZPH.** Unlike gzip (`RFC 1952`) and Zstandard (`RFC 8878`), ZPH is a project-native format intended for `zipd` archives and experimentation.
>
> - User & architecture guide: **`ZPH.md`** (this file)
> - ZPH v2 wire & engine specification (Portuguese): [`ZPH_V2_SPEC.md`](ZPH_V2_SPEC.md)
> - ZPH v1 historical specification: [`ZPH_FORMAT.md`](ZPH_FORMAT.md)
> - Official 100 MiB benchmark report: [`tools/zph-v2-bench100.md`](tools/zph-v2-bench100.md)

---

## Design Goals

| Property | How ZPH achieves it |
|---|---|
| **Ratio competitive with LZMA2** | Up to 256 MiB sliding window, 7 repeat offsets, `subFirst` LZMA-style literal delta, `BatchO1` / `pos4` context-coded literals, conditional `ML`/`OF` tables, optimal DP parser (`L4..L9`), and bijective `BCJ`/`Delta` pre-filters. |
| **Fast, vectorized-friendly decode** | Unified **4-state interleaved Forward-LSB tANS** (`probLog` `5..12`, all LUTs bounded to `<= 16 KiB` for L1d cache) with no branchy bit reversals (`bswap`/`rbit`) and `@safe` 64-bit `ExtraBits` + wildcopy `copyMatch`. |
| **100% deterministic multi-threading** | Fixed **Sync Groups** (`syncPoint = 1`) reset `reps[7]` and saved entropy tables at deterministic intervals while keeping the full LZ window intact — producing **bit-identical** compressed output across `--threads 1..128`. |
| **Memory-safe & bounded RAM** | Core codec modules compile under `@safe -preview=dip1000` with zero `@trusted`/`@system` blocks; multi-threaded decompression is capped by `--max-memory` (default `2 GiB`). |

---

## CLI Usage

The `.zph` output extension (or `--codec zph`) selects ZPH (`zipd` currently writes **ZPH v2** frames and seamlessly decodes ZPH v1, ZPH v2, skippable frames, and mixed concatenated streams):

```bash
# Compress at the default level (3) using all CPU cores
zipd compress input.bin -o input.bin.zph

# High-ratio compression (L6) with explicit thread count
zipd compress --level 6 --threads 16 input.bin -o input.bin.zph

# Maximum compression (L9, up to 256 MiB window)
zipd compress --level 9 input.bin -o input.bin.zph

# Decompress and verify integrity (respects --threads and --max-memory)
zipd decompress input.bin.zph -o input.bin
zipd test --threads 16 --max-memory 2G input.bin.zph

# Inspect frame count, block breakdown, max window, content size, and checksums
zipd info input.bin.zph
```

### Relevant CLI Options

- `--codec zph` — Force ZPH even when output does not end in `.zph` (e.g. `--stdout`).
- `--level 1..9` — Preset `1` (fastest) to `9` (maximum ratio); ZPH defaults to **`3`** (balanced speed/ratio).
- `--threads N` — Worker count `0..128` (`0` = logical CPU count). Output bytes are identical regardless of `N` for a fixed `--chunk-size`.
- `--chunk-size SIZE` — Frame size when splitting large inputs into independent frames (e.g. `16m`, `64m`, max `1 GiB`). When omitted (`0`), ZPH auto-selects **`16 MiB`** (`L <= 6`), **`32 MiB`** (`L7..L8`), or **`64 MiB`** (`L9`).
- `--max-memory SIZE` — Memory governor limit for multi-threaded decompression (default **`2 GiB`**). Caps simultaneous active frame windows and assigns spare threads to intra-frame Sync Group workers.

---

## Format Evolution: v1 vs v2

| Feature | ZPH v1 (`ZPH_FORMAT.md`) | ZPH v2 (`ZPH_V2_SPEC.md`, current) |
|---|---|---|
| Frame header version | `version = 1` | `version = 2` (adds `hasContentSize` flag) |
| Max sliding window | `128 MiB` (`windowLog 10..27`) | `256 MiB` (`windowLog 10..28`) |
| Entropy coder | Dual rANS (`16`-bit) + FSE/tANS | Unified **4-state Forward-LSB tANS** (`probLog 5..12`) |
| Pre-filters | None | Bijective **`BCJ x86-64`**, **`BCJ ARM64`**, **`Delta-1/2/4/8`** |
| Sequence model | Static order-0 literal/sequence tables | `LL` (`50`), `ML` (`120`), `OF` (`63`, 7 `reps`), `Align` (`16`), conditional `mlCtx`/`ofCtx`, `repeat` across blocks |
| Literal modes | `order0`, `pos4`, `o1`, `o1-small`, `match4` | `order0`, `pos4` (RLE shortcut), `batchO1` (baked `ctxMap`), `subAll`, `subFirst` (LZMA-style), `inlineO1`/`inlineRef` |
| Parallelism | Chunk-per-frame (`chunkSize`) | **Intra-frame Sync Groups** (`syncPoint`) + **Inter-frame `SIDX` seek index** + `1T == NT` bit-identity |
| Match finder | Hash chain / binary tree | Hash tables/chains (`L1..L3`), local binary tree (`L4`), 2-stage deterministic compact RMF (`L5..L9`) |

---

## ZPH v2 Architecture

### 1. Container, Frames, and `SIDX` Seek Index

Every ZPH stream shares the same 4-byte frame magic namespace:

- **Compressed Frame Magic:** `0x5A 0x50 0x48 0xB1` (`"ZPH\xB1"`), followed by `version` (`1` or `2`), `flags` (bit 0: `XXH64` content checksum with seed `0`; bit 1 in v2: `hasContentSize` varint), `windowLog`, blocks up to `1 MiB` (`1 << 20`), end-of-frame marker `0xFF`, and optional 8-byte little-endian `XXH64`.
- **Skippable Frame Magic:** `0x5A 0x50 0x48 0xB0` (`"ZPH\xB0"`), followed by a 4-byte LE size and arbitrary user payload bytes (skipped cleanly by `decode` and `inspect`).
- **Seekable Multi-Frame Index (`SIDX`):** Multi-frame v2 streams append an O(1) seek index inside a skippable frame tagged `"SIDX"` and terminated with footer magic `"ZPH\xB9"` and a 32-bit low `XXH64` index checksum. Compressed/decompressed offsets undergo anti-DoS validation before dispatching workers; unindexed or concatenated streams fall back seamlessly to linear frame scanning.

### 2. Block Header & Bijective Pre-Filters

Each v2 block header byte encodes:
- Bits `0..1` (`type`): `0 = raw`, `1 = rle`, `2 = compressed` (plus `0xFF` end-of-frame).
- Bits `2..4` (`filter`):
  - `0 = none` (zero-copy directly from LZ window)
  - `1 = BCJ x86-64` (`E8`/`E9` 25-bit relative-to-absolute call/jump conversion with overlap `cooldown = 3` and hash-sketch false-positive guard)
  - `2 = BCJ ARM64` (`BL` instruction `0x9400_0000` conversion)
  - `3..6 = Delta-1`, `Delta-2`, `Delta-4`, `Delta-8`
- Bit `5` (`syncPoint`): when `1`, resets `reps[7]` to `[1, 4, 8, 16, 32, 64, 128]` and clears saved `repeat` tables while **retaining the full LZ sliding window** (up to `256 MiB`).

All filters operate in pre-LZ space and are **100% bijective for arbitrary byte sequences**: decompression writes decoded LZ bytes into the sliding window first and runs inverse filters into a bounded block buffer before updating `XXH64`.

### 3. Unified 4-State Interleaved Forward-LSB tANS

All compressed ZPH v2 streams (`order0`, `pos4`, `batchO1`, `firstLits`, `LL`, `ML`, `OF`, `Align`) use a single 4-state Forward-LSB tANS engine (`zph_tans.d`, `zph_table.d`):
- `probLog` spans `5..12`, capped per multi-table family (`1 -> <=12`, `2 -> <=11`, `4 -> <=10`, `8 -> <=9`, `16 -> <=8`) so every lookup table family fits contiguously in **`<= 16 KiB`** of L1 data cache.
- LUT entries pack `[nbBits:8 | symbol:8 | newStateIdx:16]` into `uint[4096]`; `BatchO1` pre-bakes `ctxMap[256] << probLog` directly into `newStateIdx`, removing runtime context-map lookups from the 4-way decode loop.
- Streams begin with a 1-byte `startPadBits` (`0..7`), decode forward via 64-bit little-endian loads without `bswap`/`rbit` or sentinel bits, and strictly verify exact bit-level end-of-stream consumption.

### 4. Literals, Sequences & Fast-Bypass

- **Literal section (`zph_v2_enc.d` / `zph_v2_dec.d`):** supports `raw`, `rle`, `tANS`, and `repeat`; transforms `none`, `subAll` (`lit - prevMatchByte`), and `subFirst` (LZMA-style split between `firstLits` after a match vs `contLits`); and contexts `order0`, `pos4` (skipping empty or RLE sub-streams with `memset`), `batchO1` (1–8 tables via `ctxMap`), or `inlineO1`/`inlineRef`.
- **Sequence section:** encodes `nSeq` sequences over `LL` (`0..49`), `ML` (`0..119`), `OF` (`0..62`, with codes `0..6` as `7` repeat offsets and RFC 8878-style `ll == 0` shift), optional `Align` 4-bit nibbles (`ofCode >= 17`), and a forward LSB-first `ExtraBits` stream (`pos + 16 <= len` safe-chunked 64-bit reads). Conditional contexts allow `ML` to switch on `llCode == 0` (`mlCtx`) and `OF` to switch on `bucket(mlCode)` (`ofCtx`).
- **Fast-Bypass & Adaptive Splitting:** blocks whose sampled Order-0 entropy exceeds `7.95 bits/byte` with `< 1%` 4-byte hash collisions and no `Delta` gain are emitted directly as `raw` blocks without running match finding or DP; `L4..L9` dynamically split blocks at structural boundaries (e.g. code vs data transitions).

---

## Compression Levels (`L1..L9`)

Presets from `v2LevelConfig` in [`zph_v2_enc.d`](packages/compressor/source/zipd/compressor/zph_v2_enc.d); auto chunk (frame) size from [`settings.d`](packages/compressor/source/zipd/compressor/settings.d). The effective window never exceeds the frame.

| Level | Max Window | Auto Chunk | Sync Group | Match Finder | Parser | `niceLen` / `sufLen` |
|---:|---:|---:|---:|---|---|---:|
| **1** | `4 MiB` | `4 MiB` | `4 MiB` | 2-slot hash (`depth 2`) | Greedy | `64` / - |
| **2** | `2 MiB` | `4 MiB` | `2 MiB` | Hash chain (`depth 10`) | Lazy-1 | `64` / - |
| **3** *(default)* | `4 MiB` | `8 MiB` | `2 MiB` | Hash chain + `head2` (`depth 16`) | Lazy-2 | `64` / - |
| **4** | `8 MiB` (tree: `2 MiB`) | `16 MiB` | `4 MiB` | Binary tree per Sync Group (`depth 6`, `512 KiB` warm-up) | Optimal 1-arrival, 1 pass | `64` / `64` |
| **5** | `16 MiB` | `16 MiB` | `2 MiB` | RMF (`depth 16`, steps `4`/`3`) | Optimal 2-arrival, 2 passes | `96` / `48` |
| **6** | `32 MiB` | `16 MiB` | `2 MiB` | RMF (`depth 20`, steps `4`/`3`) | Optimal 2-arrival, 2 passes | `128` / `64` |
| **7** | `64 MiB` | `32 MiB` | `4 MiB` | RMF (`depth 24`, steps `16`/`12`) | Optimal 2-arrival, 2 passes | `192` / `64` |
| **8** | `64 MiB` | `32 MiB` | `4 MiB` | RMF (`depth 28`, steps `20`/`16`) | Optimal 2-arrival, 2 passes | `192` / `64` |
| **9** | `256 MiB` | `64 MiB` | `4 MiB` | RMF (`depth 32`, steps `24`/`20`) | Optimal 2-arrival, 2 passes, 2 tries | `256` / `64` |

RMF steps are `rmfSteps`/`chain4Steps`. `sufLen` is the match length that ends the candidate search; on repetitive data it matters more for ratio than the search depth.

---

## Verified 100 MiB Official Benchmark

> The table below predates the `L4..L9` retuning: `L1`/`L3` rows are current, the `L6` rows are not. See [`tools/zph-v2-bench100.md`](tools/zph-v2-bench100.md) for the per-level numbers after the change.

Measured by [`tools/zph-v2-bench100.sh`](tools/zph-v2-bench100.sh) on a **100.00 MiB (`104,857,600 B`)** mixed corpus (`35 MiB` structured logs, `30 MiB` ELF x86-64 binaries, `20 MiB` D/spec/headers/text, `15 MiB` incompressible LCG noise), compiled with **LDC 1.43** (`-O3 -release -mcpu=native -preview=dip1000`). Full details and baseline history are recorded in [`tools/zph-v2-bench100.md`](tools/zph-v2-bench100.md).

| Codec / Mode | Compressed Size | Ratio | Compress | Decompress / Verify (`test`) |
|---|---:|---:|---:|---:|
| **`ZPH v2 -L6` (auto 16m, 16T)** | **22,483,514 B** | **21.44%** | 9.89 MiB/s | Dec `1T: 391.6 / 16T: 571.1 MiB/s` · Test `1T: 468.1 / 16T: 906.6 MiB/s` |
| **`ZPH v2 -L6` (`--chunk-size 16m`, 16T)** | **22,483,514 B** | **21.44%** | 10.02 MiB/s | Dec `1T: 382.8 / 16T: 544.9 MiB/s` · Test `1T: 448.5 / 16T: 987.3 MiB/s` |
| `xz -9` (LZMA2, 16T) | 22,562,296 B | 21.52% | 4.38 MiB/s | Dec `1T: 303.5 / 16T: 328.3 MiB/s` · `/dev/null`: `16T: 346.4 MiB/s` |
| `7z -mx=9` (LZMA2, MT) | 22,565,832 B | 21.52% | 7.56 MiB/s | Test `MT: 301.8 MiB/s` |
| `xz -6` (LZMA2, 16T) | 22,643,284 B | 21.59% | 14.31 MiB/s | Dec `1T: 309.3 / 16T: 482.2 MiB/s` · `/dev/null`: `16T: 558.2 MiB/s` |
| `7z -mx=6` (MT) | 22,784,102 B | 21.73% | 12.56 MiB/s | Test `MT: 300.1 MiB/s` |
| `zstd -19` (16T) | 23,267,452 B | 22.19% | 4.20 MiB/s | Dec `1,100.6 MiB/s` · `/dev/null`: `1,434.5 MiB/s` |
| **`ZPH v2 -L3` (`1T / 16T`)** | **23,814,281 B** | **22.71%** | `52.86 / 206.35 MiB/s` | Dec `1T: 388.7 / 16T: 587.5 MiB/s` · Test `1T: 447.1 / 16T: 1,113.9 MiB/s` |
| **`ZPH v2 -L1` (`1T / 16T`)** | **24,493,355 B** | **23.36%** | `77.98 / 323.81 MiB/s` | Dec `1T: 378.8 / 16T: 616.4 MiB/s` · Test `1T: 460.6 / 16T: 1,133.1 MiB/s` |
| `zstd -9` (16T) | 24,300,182 B | 23.17% | 298.33 MiB/s | Dec `1,384.5 MiB/s` · `/dev/null`: `1,847.1 MiB/s` |
| `zstd -3` (`1T / 16T`) | 25,599,789 B | 24.41% | `520.81 / 1,317.54 MiB/s` | Dec `1T: 1,354.9 / 16T: 1,420.1 MiB/s` · `/dev/null`: `16T: 1,748.1 MiB/s` |

- **Bit-identity (`1T == 16T`):** verified via `cmp -s` on this corpus for `-L1`, `-L3`, and `-L6`.

---

## Module Map (`packages/compressor/source/zipd/compressor/`)

| Module | Responsibility |
|---|---|
| `zph_v2_format.d` | Frame headers, block headers, length/offset tables, `reps[7]` rules, `ctxMap`, `SIDX` footer, safe `copyMatch` wildcopy |
| `zph_v2_filters.d` | Bijective `BCJ x86-64` (with hash sketch), `BCJ ARM64`, and `Delta-1/2/4/8` encode/decode filters |
| `zph_tans.d` | 4-state interleaved Forward-LSB tANS (`probLog` `5..12`), baked `BatchO1` LUTs, `RevLsbBitWriter`, safe 16-step decode loop |
| `zph_table.d` | `O(alphabet)` frequency normalization and byte-aligned single/multi-table (`1..16`) serialization/parsing |
| `zph_extrabits.d` | Safe-chunked 64-bit forward LSB-first `ExtraBitsWriter` and `ExtraBitsReader` (`pos + 16 <= src.length`) |
| `zph_v2_rmf.d` | 2-stage deterministic compact `uint32[n]` Radix Match Finder (`L5..L9`) and SWAR match search |
| `zph_v2_opt.d` | Optimal DP parser (`1-arrival`/`2-arrival`), lazy reps, `match + 1 lit + rep0`, fast-bypass probe, adaptive block splitter |
| `zph_v2_enc.d` | Single-frame ZPH v2 encoder, level presets (`v2LevelConfig`), literal/sequence mode selection, table reuse |
| `zph_v2_dec.d` | Single-frame ZPH v2 decoder, frame inspector (`zphV2InspectFrame`), Stage A/B helpers |
| `zph_v2_mt.d` | Intra-frame Sync Group MT encoder, `SIDX` inter-frame + Sync Group Stage A/B/C MT decoder, `maxMemory` governor |
| `xxhash.d` | `@safe` `XXH64` streaming and one-shot hasher (`SIDX` checksum and frame content checksum) |
| `zph_format.d`, `zph_ans.d`, `zph_match.d`, `zph_enc.d`, `zph_dec.d` | ZPH v1 wire primitives, legacy v1 codec, and unified v1/v2 `zphInspect` / `zphDecode` dispatch |
