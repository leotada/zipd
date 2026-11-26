# ZPH format, version 1

ZPH ("zipd hybrid") is an experimental LZ format of this project, separate
from gzip and zstd. It keeps zstd's structure (LZ sequences, tANS/FSE
entropy coding, tables sent per block, all static within a block) and adds
the parts of LZMA that win most of its ratio, without LZMA's bit-by-bit
adaptive range coder:

| Idea | Where |
|---|---|
| Sub-literals: a literal may be stored as `L - byte[pos - rep0]` | literal transform |
| Several static literal tables per block, chosen by a cheap context (`pos & 3`, previous byte, match byte) | literal contexts |
| tANS (fractional bits) for literals, four interleaved states | literal stream |
| Four repeat offsets, and matches of a single byte | sequences |
| Offset tables picked by the match length, match length tables by position (LZMA's len-to-distance and `posState`) | sequence contexts |
| The low 4 offset bits entropy-coded (LZMA's "align" bits) | align table |
| Match lengths below 64 coded exactly, not in power-of-two buckets | match length codes |
| Blocks up to 1 MiB, windows up to 128 MiB | frame |
| Optimal parsing over a binary-tree match finder (encoder only) | `zph_enc` |

Each contextual feature is optional per block; the encoder turns it on
only where it lowers the exact cost of that block.

Nothing here depends on the host: the encoder output is the same on every
machine for the same input, level and chunking.

All integers are little endian. `varint` is unsigned LEB128 (7 bits per
byte, low groups first, high bit set on all bytes but the last), at most
10 bytes and at most 64 bits.

## Frame

```
magic        4 bytes  0x5A 0x50 0x48 0xB1   ("ZPH" and 0xB1)
version      1 byte   1
flags        1 byte   bit 0: content checksum present; bits 1-7: 0
windowLog    1 byte   10 .. 27; window = 1 << windowLog bytes
contentSize  varint   bytes of output this frame produces
blocks       until contentSize bytes are produced (none if 0)
checksum     8 bytes  XXH64 (seed 0) of the content, if flag bit 0
```

Frames may be concatenated; the output is the concatenation of their
contents. Every frame starts with empty history and the initial repeat
offsets. A decoder must reject reserved bits that are set, unknown
versions, and a `windowLog` outside the range.

## Block

```
header   1 byte   bits 0-1: type (0 raw, 1 RLE, 2 compressed, 3 reserved)
                  bits 2-7: 0
size     varint   decoded size, 1 .. 1 MiB (1 << 20)
type 0:  `size` bytes, copied to the output
type 1:  1 byte, repeated `size` times
type 2:  csize varint, then `csize` bytes of compressed block
```

A block may not produce more than the frame has left. Matches may reach
back into earlier blocks of the same frame, up to the window, but never
before the frame start.

## Compressed block

```
nLiterals   varint   literals in the block
nSequences  varint   sequences in the block
literals section     (absent if nLiterals == 0)
sequences section    (absent if nSequences == 0)
```

The block decodes to `nLiterals + sum(matchLength)` bytes, which must equal
the block's decoded size. Sequences run in order: each first emits
`literalLength` literals, then copies `matchLength` bytes from `offset`
bytes back. The literals left after the last sequence follow it.

### Literals section

```
mode   1 byte   bits 0-1: coding (0 raw, 1 RLE, 2 tANS, 3 reserved)
                bit 2:    sub-literals
                bits 3-5: context (see below); 0 unless coding is tANS
                bits 6-7: 0
raw:   nLiterals bytes (the stored values)
RLE:   1 byte, the stored value of every literal
tANS:  one table description per table of the context (see "Tables"),
       all with the same accuracy log, `tableLog`
       streamSize varint, then a backward bitstream of streamSize bytes
```

The *stored value* of a literal `L` at frame position `p` (bytes produced
in this frame before it) is `L` itself, or, with sub-literals,
`(L - ref) & 0xFF` where `ref = out[p - rep0]` if `rep0 <= p` and 0
otherwise. `rep0` is the first repeat offset at the time the literal is
produced, so it changes with every sequence.

The context picks which table decodes the literal:

| context | tables | table index |
|---|---|---|
| 0 | 1 | 0 |
| 1 | 4 | `p & 3` |
| 2 | 4 | `prev >> 6` |
| 3 | 8 | `prev >> 5` |
| 4 | 4 | `ref >> 6` |

`prev` is `out[p - 1]` (0 at the frame start) and `ref` is as above, also
for blocks without sub-literals. Contexts 5-7 are reserved.

The tANS stream holds the stored values in order, with four states: the
literal with index `i` in the block uses state `i & 3`. All tables of the
block share `tableLog`, so a state may move between tables. The decoder
first reads the initial states 0, 1, 2, 3 (`tableLog` bits each, only the
first `min(4, nLiterals)` of them). For literal `i` it looks up the cell of
its state in its context's table, emits the cell's symbol, and, unless
`i + 4 >= nLiterals`, reads `numBits` bits and sets the state to
`newState + bits`. The stream must be fully consumed.

### Sequences section

```
modes  1 byte   bits 0-1: literal lengths, bits 2-3: offsets,
                bits 4-5: match lengths
                each: 0 = table descriptions follow, 1 = RLE (1 byte symbol)
                bit 6: four offset tables, picked by the match length
                bit 7: four match length tables, picked by position
flags  1 byte   bit 0: align table present; bits 1-7: 0
tables          literal lengths (1), offsets (1 or 4), match lengths
                (1 or 4), align (if present); RLE is only valid for a
                single table
bitstream       backward, filling the rest of the block
```

Each family (literal lengths, offsets, match lengths, align) has one
state; tables of the same family share their accuracy log. The decoder
reads the initial states in that order (an RLE table has no state and no
bits). For each sequence it then:

1. takes the literal length symbol and reads its extra bits;
2. takes the match length symbol from table `mp & 3` if bit 7 is set
   (table 0 otherwise), where `mp` is the frame position where the match
   starts (after the sequence's literals), and reads its extra bits;
3. takes the offset symbol from table `bucket(mlCode)` if bit 6 is set,
   with `bucket` = 0 for codes 0-1, 1 for 2-3, 2 for 4-7 and 3 above, and
   reads its extra bits. With an align table and at least 4 extra bits,
   it reads only the high `extra - 4` bits, takes the low 4 bits from the
   align state's symbol and updates the align state (`numBits` bits);
4. unless it is the last sequence, updates the states for literal
   lengths, match lengths and offsets, in that order.

After the last sequence the align state must be 0 (the encoder starts it
there). The stream must be fully consumed.

**Literal lengths.** `v = literalLength`. Codes 0 .. 15 are `v` itself
with no extra bits. For `v >= 16`, with `b = floor(log2 v)`:
`code = 16 + 2 (b - 4) + ((v >> (b - 1)) & 1)`, followed by `b - 1` extra
bits holding `v`'s low bits. 50 codes cover `v < 2^21`; a code above 49 is
invalid.

**Match lengths.** `v = matchLength - 1` (a match is at least one byte).
Codes 0 .. 63 are `v` itself. For `v >= 64`:
`code = 64 + 4 (b - 6) + ((v >> (b - 2)) & 3)`, followed by `b - 2` extra
bits. 120 codes cover a block; a code above 119 is invalid. (Finer than the
literal lengths: on repetitive data the match lengths carry most of the
bits of a sequence.)

**Offsets.** Codes 0 .. 3 select repeat offset 0 .. 3. Code `4 + s` is a
new offset `d = 1 + x`: for `x < 4`, `s = x`; otherwise, with
`b = floor(log2 x)`, `s = 2 b + ((x >> (b - 1)) & 1)` and `b - 1` extra bits
follow. The largest code is 4 + 53 (offsets up to 2^27).

**Repeat offsets.** Four offsets, initially 1, 4, 8, 16, carried across
the blocks of a frame. Using repeat offset `k` moves it to the front. A new
offset is pushed to the front and the last one drops out. An offset larger
than the bytes produced in the frame, or than the window, is invalid.

## Tables

A table description is zstd's FSE table description (RFC 8878 §4.1.1),
including its leading 4-bit accuracy log, with these limits:

```
literal tables:  accuracy log 5 .. 11, up to 256 symbols
sequence tables: accuracy log 5 .. 10, up to 50 (literal lengths),
                 120 (match lengths), 58 (offsets) or 16 (align) symbols
```

A literal table that no literal uses still has a description; the
encoder sends any valid one (one symbol with the full table). Tables are
built as in zstd: symbols with probability "less than 1" take the last
cells, the others are spread with step `(size >> 1) + (size >> 3) + 3`.
A single symbol may hold the whole table, in which case it costs no bits.
