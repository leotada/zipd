/**
 * Constants and small codecs shared by the ZPH encoder and decoder:
 * frame magic, varints, length and offset codes. See `ZPH_FORMAT.md`.
 */
module zipd.compressor.zph_format;

import core.bitop : bsr;

@safe:

/// Frame magic: "ZPH" and 0xB1.
static immutable ubyte[4] zphMagic = [0x5A, 0x50, 0x48, 0xB1];
/// Skippable frame magic: "ZPH" and 0xB0.
static immutable ubyte[4] zphSkipMagic = [0x5A, 0x50, 0x48, 0xB0];
/// Format version written and accepted.
enum ubyte zphVersion = 1;
/// Frame flag: XXH64 of the content follows the last block.
enum ubyte zphFlagChecksum = 1;

enum uint zphMinWindowLog = 10;
enum uint zphMaxWindowLog = 27;
/// Largest decoded block.
enum size_t zphBlockMax = 1 << 20;

/// Block types.
enum ZphBlock : ubyte
{
    raw = 0,
    rle = 1,
    compressed = 2,
}

/// Literal codings.
enum ZphLitCoding : ubyte
{
    raw = 0,
    rle = 1,
    ans = 2,
}

/// Literal contexts: the number of tables each one selects among.
static immutable ubyte[5] zphContextTables = [1, 4, 4, 8, 4];
enum uint zphContextCount = 5;
enum uint zphMaxLitTables = 8;

/// Repeat offsets at the start of every frame.
static immutable uint[4] zphInitialReps = [1, 4, 8, 16];

/// Symbols of the length and offset alphabets.
enum uint zphLenSymbols = 50;
enum uint zphMlSymbols = 120;
enum uint zphOffSymbols = 58;
/// Largest accuracy logs.
enum uint zphLitMaxLog = 11;
enum uint zphSeqMaxLog = 10;

/// Align table: the low 4 bits of offsets with at least 4 extra bits.
enum uint zphAlignSymbols = 16;
/// Tables a sequence family may select among.
enum uint zphSeqTables = 4;

/// Offset table picked by the match length code.
uint zphOfBucket(uint mlCode) pure nothrow @nogc
{
    return mlCode < 2 ? 0 : mlCode < 4 ? 1 : mlCode < 8 ? 2 : 3;
}

/// Table index for a literal under `context`.
uint zphContextIndex(uint context, size_t pos, uint prev, uint refByte)
    pure nothrow @nogc
{
    switch (context)
    {
        case 1: return cast(uint) pos & 3;
        case 2: return prev >> 6;
        case 3: return prev >> 5;
        case 4: return refByte >> 6;
        default: return 0;
    }
}

bool isZphMagic(scope const(ubyte)[] src) pure nothrow @nogc
{
    return src.length >= 4
        && (src[0 .. 4] == zphMagic[] || src[0 .. 4] == zphSkipMagic[]);
}

// ------------------------------------------------------------------ //
// Varints

/// Append `v` as LEB128 at `dst[pos .. ]`. Returns false if it does not
/// fit.
bool putVarint(scope ubyte[] dst, ref size_t pos, ulong v) pure nothrow @nogc
{
    do
    {
        if (pos >= dst.length)
            return false;
        const b = cast(ubyte)(v & 0x7F);
        v >>= 7;
        dst[pos++] = cast(ubyte)(b | (v != 0 ? 0x80 : 0));
    }
    while (v != 0);
    return true;
}

/// Read a LEB128 value at `src[pos .. ]`. Fails on truncation, more than
/// 64 bits, or a redundant trailing zero group.
bool getVarint(scope const(ubyte)[] src, ref size_t pos, out ulong v)
    pure nothrow @nogc
{
    v = 0;
    foreach (i; 0 .. 10)
    {
        if (pos >= src.length)
            return false;
        const b = src[pos++];
        if (i == 9 && b > 1)
            return false;
        v |= cast(ulong)(b & 0x7F) << (7 * i);
        if ((b & 0x80) == 0)
            return b != 0 || i == 0;
    }
    return false;
}

// ------------------------------------------------------------------ //
// Length codes (literal lengths, and match lengths minus one)

uint lenCode(uint v) pure nothrow @nogc
{
    if (v < 16)
        return v;
    const b = cast(uint) bsr(v);
    return 16 + 2 * (b - 4) + ((v >> (b - 1)) & 1);
}

uint lenExtraBits(uint code) pure nothrow @nogc
{
    return code < 16 ? 0 : 4 + (code - 16) / 2 - 1;
}

uint lenBase(uint code) pure nothrow @nogc
{
    if (code < 16)
        return code;
    const b = 4 + (code - 16) / 2;
    return (2u | ((code - 16) & 1)) << (b - 1);
}

// ------------------------------------------------------------------ //
// Match length codes (match length minus one): finer than the literal
// length codes, since lengths carry most of a sequence's bits on
// repetitive data.

uint mlCodeOf(uint v) pure nothrow @nogc
{
    if (v < 64)
        return v;
    const b = cast(uint) bsr(v);
    return 64 + 4 * (b - 6) + ((v >> (b - 2)) & 3);
}

uint mlExtraBits(uint code) pure nothrow @nogc
{
    return code < 64 ? 0 : 6 + (code - 64) / 4 - 2;
}

uint mlBase(uint code) pure nothrow @nogc
{
    if (code < 64)
        return code;
    const b = 6 + (code - 64) / 4;
    return (4u | ((code - 64) & 3)) << (b - 2);
}

// ------------------------------------------------------------------ //
// Offset codes: 0 .. 3 repeat offsets, 4 + slot for a new offset

/// Code for a new offset `d >= 1`.
uint offCode(uint d) pure nothrow @nogc
{
    const x = d - 1;
    if (x < 4)
        return 4 + x;
    const b = cast(uint) bsr(x);
    return 4 + 2 * b + ((x >> (b - 1)) & 1);
}

uint offExtraBits(uint code) pure nothrow @nogc
{
    const s = code - 4;
    return s < 4 ? 0 : s / 2 - 1;
}

/// Smallest offset of a new-offset code.
uint offBase(uint code) pure nothrow @nogc
{
    const s = code - 4;
    if (s < 4)
        return 1 + s;
    const b = s / 2;
    return 1 + ((2u | (s & 1)) << (b - 1));
}

/// The code functions as tables, for the decoder's inner loop.
static immutable ubyte[zphLenSymbols] lenBitsTable = () {
    ubyte[zphLenSymbols] t;
    foreach (c; 0 .. zphLenSymbols)
        t[c] = cast(ubyte) lenExtraBits(c);
    return t;
}();
/// ditto
static immutable uint[zphLenSymbols] lenBaseTable = () {
    uint[zphLenSymbols] t;
    foreach (c; 0 .. zphLenSymbols)
        t[c] = lenBase(c);
    return t;
}();
/// ditto
static immutable ubyte[zphMlSymbols] mlBitsTable = () {
    ubyte[zphMlSymbols] t;
    foreach (c; 0 .. zphMlSymbols)
        t[c] = cast(ubyte) mlExtraBits(c);
    return t;
}();
/// ditto
static immutable uint[zphMlSymbols] mlBaseTable = () {
    uint[zphMlSymbols] t;
    foreach (c; 0 .. zphMlSymbols)
        t[c] = mlBase(c);
    return t;
}();
/// ditto (entries 0 .. 3, the repeat codes, are zero)
static immutable ubyte[zphOffSymbols] offBitsTable = () {
    ubyte[zphOffSymbols] t;
    foreach (c; 4 .. zphOffSymbols)
        t[c] = cast(ubyte) offExtraBits(c);
    return t;
}();
/// ditto
static immutable uint[zphOffSymbols] offBaseTable = () {
    uint[zphOffSymbols] t;
    foreach (c; 4 .. zphOffSymbols)
        t[c] = offBase(c);
    return t;
}();

@safe unittest
{
    foreach (v; 0 .. 1u << 21)
    {
        const c = lenCode(v);
        assert(c < zphLenSymbols);
        const e = lenExtraBits(c);
        assert(v >= lenBase(c) && v - lenBase(c) < (1u << e));
    }
    // A match is at most one block long.
    foreach (uint v; 0 .. cast(uint) zphBlockMax)
    {
        const c = mlCodeOf(v);
        assert(c < zphMlSymbols && (v < 64) == (c < 64));
        assert(v >= mlBase(c) && v - mlBase(c) < (1u << mlExtraBits(c)));
    }
    foreach (uint d; 1 .. 1u << 20)
    {
        const c = offCode(d);
        assert(c >= 4 && c < zphOffSymbols);
        assert(d >= offBase(c) && d - offBase(c) < (1u << offExtraBits(c)));
    }
    assert(offCode(1u << 27) == zphOffSymbols - 1);
    const top = offCode(1u << 27);
    assert((1u << 27) - offBase(top) < (1u << offExtraBits(top)));
}

@safe unittest
{
    ubyte[10] b;
    foreach (v; [0UL, 1, 127, 128, 300, 1UL << 35, ulong.max])
    {
        size_t p = 0;
        assert(putVarint(b[], p, v));
        size_t q = 0;
        ulong w;
        assert(getVarint(b[0 .. p], q, w) && w == v && q == p);
    }
    size_t q = 0;
    ulong w;
    ubyte[2] redundant = [0x80, 0x00];
    assert(!getVarint(redundant[], q, w));
    q = 0;
    ubyte[1] cut = [0x80];
    assert(!getVarint(cut[], q, w));
}
