/**
 * Core ZPH v2 frame, block, offset, context-map, SIDX seek-index,
 * and match-copy primitives (`ZPH_V2_SPEC.md` §§2–4, §7.1, §8.2, §10.2).
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_v2_format;

import core.bitop : bsr;
import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, noError,
    success, failure;
import zipd.compressor.xxhash : xxh64Low32;
import zipd.compressor.zph_format : zphMagic, zphFmtSkipMagic = zphSkipMagic,
    putVarint, getVarint, lenCode, lenExtraBits, lenBase, lenBitsTable,
    lenBaseTable, mlCodeOf, mlExtraBits, mlBase, mlBitsTable, mlBaseTable,
    zphOfBucket;
import zipd.compressor.zph_table : load32LE, store32LE;

@safe:

// Re-exported shared length/bucket helpers for v2 modules.
public alias v2LenCode = lenCode;
public alias v2LenExtraBits = lenExtraBits;
public alias v2LenBase = lenBase;
public alias v2LenBitsTable = lenBitsTable;
public alias v2LenBaseTable = lenBaseTable;
public alias v2MlCodeOf = mlCodeOf;
public alias v2MlExtraBits = mlExtraBits;
public alias v2MlBase = mlBase;
public alias v2MlBitsTable = mlBitsTable;
public alias v2MlBaseTable = mlBaseTable;
public alias v2OfBucket = zphOfBucket;

/// Skippable frame magic ("ZPH\xB0").
public alias zphSkipMagic = zphFmtSkipMagic;
/// Seekable index tag ("SIDX").
static immutable ubyte[4] zphSidxTag = [0x53, 0x49, 0x44, 0x58];
/// Seekable index footer magic ("ZPH\xB9").
static immutable ubyte[4] zphSidxFooterMagic = [0x5A, 0x50, 0x48, 0xB9];

enum ubyte zphV2Version = 2;
enum ubyte zphV2FlagChecksum = 1;
enum ubyte zphV2FlagContentSize = 2;
enum ubyte zphV2FlagsReservedMask = 0xFC;

enum uint zphV2MinWindowLog = 10;
enum uint zphV2MaxWindowLog = 28;
enum size_t zphV2BlockMax = 1 << 20;
enum ubyte zphV2EndOfFrame = 0xFF;

enum uint zphV2NumReps = 7;
static immutable uint[7] zphV2InitialReps = [1, 4, 8, 16, 32, 64, 128];

enum uint zphV2LenSymbols = 50;
enum uint zphV2MlSymbols = 120;
enum uint zphV2OffSymbols = 63;
enum uint zphV2AlignSymbols = 16;
enum uint zphV2AlignThreshold = 17;

enum ZphV2BlockType : ubyte
{
    raw = 0,
    rle = 1,
    compressed = 2,
    endOfFrame = 3,
}

enum ZphV2Filter : ubyte
{
    none = 0,
    bcjX86 = 1,
    bcjArm64 = 2,
    delta1 = 3,
    delta2 = 4,
    delta4 = 5,
    delta8 = 6,
}

enum ZphV2LitCoding : ubyte
{
    raw = 0,
    rle = 1,
    tans = 2,
    repeat = 3,
}

enum ZphV2LitTransform : ubyte
{
    none = 0,
    subAll = 1,
    subFirst = 2,
}

enum ZphV2LitContext : ubyte
{
    order0 = 0,
    pos4 = 1,
    batchO1 = 2,
    inlineO1 = 3,
    inlineRef = 4,
}

enum ZphV2CtxMapMode : ubyte
{
    preset = 0,
    rawPacked = 1,
    rle = 2,
}

enum ZphV2SeqMode : ubyte
{
    newTable = 0,
    rle = 1,
    repeat = 2,
}

enum ZphV2AlignMode : ubyte
{
    off = 0,
    rle = 1,
    newTable = 2,
    repeat = 3,
}

bool isZphSkipMagic(scope const(ubyte)[] src) pure nothrow @nogc
{
    return src.length >= 4 && src[0 .. 4] == zphSkipMagic[];
}

bool isZphV2OrSkipMagic(scope const(ubyte)[] src) pure nothrow @nogc
{
    return src.length >= 4
        && (src[0 .. 4] == zphMagic[] || src[0 .. 4] == zphSkipMagic[]);
}

/// Pack a v2 block header byte (`endOfFrame` always produces `0xFF`).
bool packV2BlockHeader(
    ZphV2BlockType type,
    ZphV2Filter filter,
    bool syncPoint,
    out ubyte hdr) pure nothrow @nogc
{
    hdr = 0;
    if (type == ZphV2BlockType.endOfFrame)
    {
        if (filter != ZphV2Filter.none || syncPoint)
            return false;
        hdr = zphV2EndOfFrame;
        return true;
    }
    if (filter > ZphV2Filter.delta8)
        return false;
    hdr = cast(ubyte)(cast(uint) type
        | (cast(uint) filter << 2)
        | (syncPoint ? 0x20u : 0u));
    return true;
}

/// Unpack and strictly validate a v2 block header byte (`ZPH_V2_SPEC.md` §4.1).
bool unpackV2BlockHeader(
    ubyte hdr,
    out ZphV2BlockType type,
    out ZphV2Filter filter,
    out bool syncPoint) pure nothrow @nogc
{
    if (hdr == zphV2EndOfFrame)
    {
        type = ZphV2BlockType.endOfFrame;
        filter = ZphV2Filter.none;
        syncPoint = false;
        return true;
    }
    if ((hdr & 0xC0) != 0)
        return false;
    immutable uint t = hdr & 0x03;
    immutable uint f = (hdr >> 2) & 0x07;
    if (t == ZphV2BlockType.endOfFrame || f > ZphV2Filter.delta8)
        return false;
    type = cast(ZphV2BlockType) t;
    filter = cast(ZphV2Filter) f;
    syncPoint = (hdr & 0x20) != 0;
    return true;
}

// ------------------------------------------------------------------ //
// Offset Codes & 7-Repeat State Machine

/// Offset symbol code (`7..62`) for a new distance `1 <= d <= 2^28`.
uint v2OffCode(uint d) pure nothrow @nogc
{
    assert(d >= 1 && d <= (1u << 28));
    immutable uint x = d - 1;
    if (x < 4)
        return 7 + x;
    immutable uint b = cast(uint) bsr(x);
    return 7 + 2 * b + ((x >> (b - 1)) & 1);
}

/// Extra bit count for an offset code `0..62`.
uint v2OffExtraBits(uint code) pure nothrow @nogc
{
    if (code < 7)
        return 0;
    immutable uint s = code - 7;
    return s < 4 ? 0 : s / 2 - 1;
}

/// Smallest offset represented by offset code `code` (`0` for repeat codes `0..6`).
uint v2OffBase(uint code) pure nothrow @nogc
{
    if (code < 7)
        return 0;
    immutable uint s = code - 7;
    if (s < 4)
        return 1 + s;
    immutable uint b = s / 2;
    return 1 + ((2u | (s & 1)) << (b - 1));
}

static assert(v2OffExtraBits(16) == 3
    && v2OffExtraBits(17) == 4
    && v2OffBase(62) + (1u << v2OffExtraBits(62)) - 1 == (1u << 28));

static immutable ubyte[zphV2OffSymbols] v2OffBitsTable = () {
    ubyte[zphV2OffSymbols] t;
    foreach (c; 0 .. zphV2OffSymbols)
        t[c] = cast(ubyte) v2OffExtraBits(c);
    return t;
}();

static immutable uint[zphV2OffSymbols] v2OffBaseTable = () {
    uint[zphV2OffSymbols] t;
    foreach (c; 0 .. zphV2OffSymbols)
        t[c] = v2OffBase(c);
    return t;
}();

/// Deterministic 7-repeat update without deduplication (`ZPH_V2_SPEC.md` §8.2).
pragma(inline, true)
uint v2UpdateReps(ref uint[7] reps, uint litLen, uint ofC, uint ofx)
    pure nothrow @nogc
{
    assert(ofC < zphV2OffSymbols);
    uint offset;
    if (ofC >= 7)
    {
        offset = v2OffBaseTable[ofC] + ofx;
        foreach_reverse (i; 1 .. 7)
            reps[i] = reps[i - 1];
        reps[0] = offset;
    }
    else if (litLen > 0)
    {
        offset = reps[ofC];
        foreach_reverse (i; 1 .. ofC + 1)
            reps[i] = reps[i - 1];
        reps[0] = offset;
    }
    else if (ofC < 6)
    {
        offset = reps[ofC + 1];
        foreach_reverse (i; 1 .. ofC + 2)
            reps[i] = reps[i - 1];
        reps[0] = offset;
    }
    else
    {
        offset = reps[0] > 1 ? reps[0] - 1 : 1;
        foreach_reverse (i; 1 .. 7)
            reps[i] = reps[i - 1];
        reps[0] = offset;
    }
    return offset;
}

// ------------------------------------------------------------------ //
// Context Map (ctxMap[256])

private ubyte classifyByte8(uint b) pure nothrow @nogc
{
    if (b == 0)
        return 0; // null
    if (b == ' ' || b == '\t' || b == '\n' || b == '\r')
        return 2; // whitespace
    if (b < 32 || b == 127)
        return 1; // control
    if (b >= '0' && b <= '9')
        return 3; // digits
    if (b >= 'A' && b <= 'Z')
        return 4; // upper
    if (b >= 'a' && b <= 'z')
        return 5; // lower
    if (b < 128)
        return 6; // punctuation
    return 7;     // high bytes
}

/// Fills `map[0 .. 256]` with the canonical preset cluster map for `kLog` in `1..3`.
void zphV2PresetCtxMap(uint kLog, scope ubyte[] map) pure nothrow @nogc
{
    assert(kLog >= 1 && kLog <= 3 && map.length >= 256);
    foreach (s; 0 .. 256)
    {
        immutable ubyte c8 = classifyByte8(s);
        if (kLog == 3)
            map[s] = c8;
        else if (kLog == 2)
            map[s] = cast(ubyte)(c8 >> 1);
        else
            map[s] = (c8 >= 3 && c8 <= 6) ? 1 : 0;
    }
}

/// Encodes `map[0 .. 256]` using the most compact valid mode (`preset`, `rle`, or `rawPacked`).
Result!size_t writeV2CtxMap(
    uint kLog,
    scope const(ubyte)[] map,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (kLog < 1 || kLog > 3 || map.length < 256)
        return failure!size_t(ErrorKind.invalidArgs, "invalid ctxMap encode args");
    immutable uint maxC = 1u << kLog;
    foreach (c; map[0 .. 256])
    {
        if (c >= maxC)
            return failure!size_t(ErrorKind.invalidArgs, "ctxMap entry exceeds 1 << kLog");
    }

    ubyte[256] preset = void;
    zphV2PresetCtxMap(kLog, preset[]);
    if (map[0 .. 256] == preset[])
    {
        if (dst.length < 1)
            return failure!size_t(ErrorKind.invalidArgs, "ctxMap dst buffer too small");
        dst[0] = cast(ubyte)(kLog | (cast(uint) ZphV2CtxMapMode.preset << 2));
        return success!size_t(1);
    }

    // Build RLE candidate (`[runMinus1 : 5b | cluster : 3b]`, run 1..32).
    ubyte[256] rleBuf = void;
    size_t rleLen = 0;
    size_t i = 0;
    while (i < 256)
    {
        immutable ubyte c = map[i];
        size_t run = 1;
        while (run < 32 && i + run < 256 && map[i + run] == c)
            ++run;
        rleBuf[rleLen++] = cast(ubyte)(((run - 1) << 3) | c);
        i += run;
    }

    immutable size_t packedLen = 32 * kLog;
    if (rleLen <= packedLen)
    {
        if (dst.length < 1 + rleLen)
            return failure!size_t(ErrorKind.invalidArgs, "ctxMap dst buffer too small");
        dst[0] = cast(ubyte)(kLog | (cast(uint) ZphV2CtxMapMode.rle << 2));
        dst[1 .. 1 + rleLen] = rleBuf[0 .. rleLen];
        return success!size_t(1 + rleLen);
    }

    if (dst.length < 1 + packedLen)
        return failure!size_t(ErrorKind.invalidArgs, "ctxMap dst buffer too small");
    dst[0] = cast(ubyte)(kLog | (cast(uint) ZphV2CtxMapMode.rawPacked << 2));
    size_t pos = 1;
    uint acc = 0;
    uint bits = 0;
    foreach (s; 0 .. 256)
    {
        acc |= (cast(uint) map[s]) << bits;
        bits += kLog;
        while (bits >= 8)
        {
            dst[pos++] = cast(ubyte)(acc & 0xFF);
            acc >>= 8;
            bits -= 8;
        }
    }
    assert(bits == 0 && pos == 1 + packedLen);
    return success!size_t(pos);
}

/// Decodes `ctxMap[256]` and returns bytes consumed, rejecting reserved bits or malformed data.
Result!size_t readV2CtxMap(
    scope const(ubyte)[] src,
    out uint kLog,
    scope ubyte[] map) pure nothrow @nogc
{
    kLog = 0;
    if (map.length < 256)
        return failure!size_t(ErrorKind.invalidArgs, "ctxMap output buffer too small");
    if (src.length < 1)
        return failure!size_t(ErrorKind.corruptInput, "truncated ctxMap header");

    immutable ubyte hdr = src[0];
    if ((hdr & 0xF0) != 0)
        return failure!size_t(ErrorKind.corruptInput, "reserved bits set in ctxMap header");
    immutable uint kl = hdr & 0x03;
    immutable uint mode = (hdr >> 2) & 0x03;
    if (kl == 0 || mode == 3)
        return failure!size_t(ErrorKind.corruptInput, "invalid ctxMap kLog or mode");

    kLog = kl;
    immutable uint maxC = 1u << kl;

    if (mode == ZphV2CtxMapMode.preset)
    {
        zphV2PresetCtxMap(kl, map);
        return success!size_t(1);
    }

    if (mode == ZphV2CtxMapMode.rawPacked)
    {
        immutable size_t packedLen = 32 * kl;
        if (src.length < 1 + packedLen)
            return failure!size_t(ErrorKind.corruptInput, "truncated rawPacked ctxMap");
        immutable uint mask = maxC - 1;
        size_t pos = 1;
        uint acc = 0;
        uint bits = 0;
        foreach (s; 0 .. 256)
        {
            while (bits < kl)
            {
                acc |= cast(uint) src[pos++] << bits;
                bits += 8;
            }
            map[s] = cast(ubyte)(acc & mask);
            acc >>= kl;
            bits -= kl;
        }
        return success!size_t(1 + packedLen);
    }

    // ZphV2CtxMapMode.rle
    size_t pos = 1;
    size_t idx = 0;
    while (idx < 256)
    {
        if (pos >= src.length)
            return failure!size_t(ErrorKind.corruptInput, "truncated RLE ctxMap");
        immutable ubyte b = src[pos++];
        immutable uint run = (b >> 3) + 1;
        immutable ubyte c = b & 0x07;
        if (c >= maxC || idx + run > 256)
            return failure!size_t(ErrorKind.corruptInput, "invalid RLE ctxMap run or cluster");
        map[idx .. idx + run] = c;
        idx += run;
    }
    return success!size_t(pos);
}

// ------------------------------------------------------------------ //
// Seekable Multi-Frame Index Footer (SIDX)

struct ZphSidxEntry
{
    ulong compSize;
    ulong uncompSize;
}

/// Serializes `entries` as a valid ZPH v2 SIDX Skippable Frame footer.
Result!size_t writeV2SidxFooter(
    scope const(ZphSidxEntry)[] entries,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (entries.length > uint.max)
        return failure!size_t(ErrorKind.invalidArgs, "SIDX numFrames exceeds uint32");
    if (dst.length < 28)
        return failure!size_t(ErrorKind.invalidArgs, "SIDX buffer too small");

    size_t pos = 16;
    foreach (e; entries)
    {
        if (!putVarint(dst, pos, e.compSize) || !putVarint(dst, pos, e.uncompSize))
            return failure!size_t(ErrorKind.invalidArgs, "SIDX buffer too small");
    }
    immutable size_t entriesEnd = pos;
    immutable size_t totalSize = entriesEnd + 12;
    if (totalSize > dst.length)
        return failure!size_t(ErrorKind.invalidArgs, "SIDX buffer too small");
    if (totalSize > uint.max)
        return failure!size_t(ErrorKind.invalidArgs, "SIDX footer exceeds 4 GiB limit");

    dst[0 .. 4] = zphSkipMagic[];
    store32LE(dst, 4, cast(uint)(totalSize - 8));
    dst[8 .. 12] = zphSidxTag[];
    store32LE(dst, 12, cast(uint) entries.length);

    immutable uint chk = xxh64Low32(dst[8 .. entriesEnd]);
    store32LE(dst, pos, chk);
    pos += 4;
    store32LE(dst, pos, cast(uint) totalSize);
    pos += 4;
    dst[pos .. pos + 4] = zphSidxFooterMagic[];
    pos += 4;
    return success!size_t(pos);
}

/// Validates and parses an SIDX footer at the end of `fileData`.
/// Returns false on missing, corrupted, overflowed, or concatenated indexes.
bool readV2SidxFooter(
    scope const(ubyte)[] fileData,
    out ZphSidxEntry[] entries,
    out ulong dataEndOffset) @safe pure nothrow
{
    entries = null;
    dataEndOffset = 0;

    if (fileData.length < 28)
        return false;
    if (fileData[$ - 4 .. $] != zphSidxFooterMagic[])
        return false;

    immutable uint backOffset = load32LE(fileData, fileData.length - 8);
    if (backOffset < 28 || backOffset > fileData.length)
        return false;

    immutable size_t sidxStart = fileData.length - backOffset;
    if (fileData[sidxStart .. sidxStart + 4] != zphSkipMagic[])
        return false;

    immutable uint payloadSize = load32LE(fileData, sidxStart + 4);
    if (payloadSize != backOffset - 8)
        return false;
    if (fileData[sidxStart + 8 .. sidxStart + 12] != zphSidxTag[])
        return false;

    immutable uint numFrames = load32LE(fileData, sidxStart + 12);
    immutable size_t entriesStart = sidxStart + 16;
    immutable size_t checksumPos = fileData.length - 12;
    if (checksumPos < entriesStart)
        return false;

    // Anti-DoS: each entry needs >= 2 bytes (2 varints).
    immutable size_t entriesRegionLen = checksumPos - entriesStart;
    if (cast(ulong) numFrames * 2 > entriesRegionLen)
        return false;

    immutable uint expectedChk = load32LE(fileData, checksumPos);
    if (xxh64Low32(fileData[sidxStart + 8 .. checksumPos]) != expectedChk)
        return false;

    auto parsed = new ZphSidxEntry[numFrames];
    size_t p = entriesStart;
    ulong sumComp = 0;
    foreach (i; 0 .. numFrames)
    {
        ulong cs = 0;
        ulong us = 0;
        if (!getVarint(fileData[0 .. checksumPos], p, cs)
            || !getVarint(fileData[0 .. checksumPos], p, us))
            return false;
        if (cs < 4 || cs > ulong.max - sumComp || sumComp + cs > sidxStart)
            return false;
        immutable size_t frameOff = cast(size_t) sumComp;
        if (!isZphV2OrSkipMagic(fileData[frameOff .. sidxStart]))
            return false;
        sumComp += cs;
        parsed[i] = ZphSidxEntry(cs, us);
    }

    if (p != checksumPos || sumComp != sidxStart)
        return false;

    entries = parsed;
    dataEndOffset = sidxStart;
    return true;
}

// ------------------------------------------------------------------ //
// Safe Non-Overlapping Match Copy

/// Copies `len` bytes from `dst[pos - offset .. ]` to `dst[pos .. pos + len]`,
/// repeating patterns when `offset < len`, without overwriting past `pos + len`
/// or triggering slice-overlap errors in `@safe` D.
pragma(inline, true)
void v2CopyMatch(
    scope ubyte[] dst,
    size_t pos,
    size_t offset,
    size_t len) pure nothrow @nogc
{
    assert(offset >= 1 && offset <= pos);
    assert(pos + len <= dst.length);
    if (len == 0)
        return;

    immutable size_t from = pos - offset;
    if (offset >= 16)
    {
        size_t done = 0;
        while (done + 16 <= len)
        {
            dst[pos + done .. pos + done + 16] =
                dst[from + done .. from + done + 16];
            done += 16;
        }
        if (done + 8 <= len)
        {
            dst[pos + done .. pos + done + 8] =
                dst[from + done .. from + done + 8];
            done += 8;
        }
        if (done + 4 <= len)
        {
            dst[pos + done .. pos + done + 4] =
                dst[from + done .. from + done + 4];
            done += 4;
        }
        foreach (k; done .. len)
            dst[pos + k] = dst[from + k];
        return;
    }

    if (offset >= 8)
    {
        size_t done = 0;
        while (done + 8 <= len)
        {
            dst[pos + done .. pos + done + 8] = dst[from + done .. from + done + 8];
            done += 8;
        }
        if (done + 4 <= len)
        {
            dst[pos + done .. pos + done + 4] = dst[from + done .. from + done + 4];
            done += 4;
        }
        foreach (k; done .. len)
            dst[pos + k] = dst[from + k];
        return;
    }

    if (offset == 1)
    {
        dst[pos .. pos + len] = dst[from];
        return;
    }

    ubyte[16] pat = void;
    foreach (k; 0 .. 16)
        pat[k] = dst[from + (k % offset)];
    immutable size_t step = (16 / offset) * offset;
    size_t done = 0;
    while (done + step <= len)
    {
        dst[pos + done .. pos + done + step] = pat[0 .. step];
        done += step;
    }
    if (done < len)
        dst[pos + done .. pos + len] = pat[0 .. len - done];
}

/// Copies 16 bytes from `src[sAt .. sAt + 16]` to `dst[dAt .. dAt + 16]` without slice-copy hooks.
pragma(inline, true)
pragma(inline, true)
package void v2Copy16At(
    scope ubyte[] dst,
    size_t dAt,
    scope const(ubyte)[] src,
    size_t sAt) pure nothrow @nogc
{
    immutable ubyte[16] tmp = src[sAt .. sAt + 16];
    dst[dAt .. dAt + 16] = tmp[];
}

pragma(inline, true)
package void v2Copy8At(
    scope ubyte[] dst,
    size_t dAt,
    scope const(ubyte)[] src,
    size_t sAt) pure nothrow @nogc
{
    immutable ubyte[8] tmp = src[sAt .. sAt + 8];
    dst[dAt .. dAt + 8] = tmp[];
}

/// Fast wildcopy variant for decoder window buffers with >= 16 bytes slack past `pos + len`.
pragma(inline, true)
package void v2CopyMatchWild(
    scope ubyte[] dst,
    size_t pos,
    size_t offset,
    size_t len) pure nothrow @nogc
{
    assert(offset >= 1 && offset <= pos);
    assert(pos + len <= dst.length);
    if (len == 0)
        return;

    if (offset >= 16 && pos + len + 16 <= dst.length)
    {
        immutable size_t from = pos - offset;
        if (len <= 16)
        {
            v2Copy16At(dst, pos, dst, from);
            return;
        }
        size_t done = 0;
        while (done < len)
        {
            v2Copy16At(dst, pos + done, dst, from + done);
            done += 16;
        }
        return;
    }
    if (offset >= 8 && pos + len + 8 <= dst.length)
    {
        immutable size_t from = pos - offset;
        size_t done = 0;
        while (done < len)
        {
            v2Copy8At(dst, pos + done, dst, from + done);
            done += 8;
        }
        return;
    }
    v2CopyMatch(dst, pos, offset, len);
}

// ------------------------------------------------------------------ //
// Unit Tests

@safe unittest
{
    // 1. Block header pack/unpack validation
    foreach (t; [ZphV2BlockType.raw, ZphV2BlockType.rle, ZphV2BlockType.compressed])
    {
        foreach (f; 0 .. 7)
        {
            foreach (sp; [false, true])
            {
                ubyte hdr;
                assert(packV2BlockHeader(t, cast(ZphV2Filter) f, sp, hdr));
                ZphV2BlockType ot;
                ZphV2Filter of;
                bool osp;
                assert(unpackV2BlockHeader(hdr, ot, of, osp));
                assert(ot == t && of == cast(ZphV2Filter) f && osp == sp);
            }
        }
    }
    ubyte eofHdr;
    assert(packV2BlockHeader(ZphV2BlockType.endOfFrame, ZphV2Filter.none, false, eofHdr));
    assert(eofHdr == zphV2EndOfFrame);
    assert(!packV2BlockHeader(ZphV2BlockType.endOfFrame, ZphV2Filter.none, true, eofHdr));

    ZphV2BlockType ot;
    ZphV2Filter of;
    bool osp;
    assert(unpackV2BlockHeader(zphV2EndOfFrame, ot, of, osp)
        && ot == ZphV2BlockType.endOfFrame && of == ZphV2Filter.none && !osp);
    // Reserved filter=7, reserved type=3 with non-0xFF, and bits 6..7 set must reject
    assert(!unpackV2BlockHeader(0x1E, ot, of, osp));
    assert(!unpackV2BlockHeader(0x03, ot, of, osp));
    assert(!unpackV2BlockHeader(0x40, ot, of, osp));
    assert(!unpackV2BlockHeader(0xBF, ot, of, osp));
}

@safe unittest
{
    // 2. v2OffCode / v2OffBase / v2OffExtraBits exhaustive boundaries
    foreach (uint d; 1 .. 1025)
    {
        immutable c = v2OffCode(d);
        assert(c >= 7 && c < zphV2OffSymbols);
        immutable base = v2OffBaseTable[c];
        immutable eb = v2OffBitsTable[c];
        assert(d >= base && d < base + (1u << eb));
        if (d >= 33)
            assert(c >= zphV2AlignThreshold && eb >= 4);
        else
            assert(c < zphV2AlignThreshold && eb < 4);
    }
    foreach (p; 2 .. 28)
    {
        immutable uint pow2 = 1u << p;
        foreach (delta; [-1, 0, 1])
        {
            immutable uint d = pow2 + delta;
            immutable c = v2OffCode(d);
            immutable base = v2OffBaseTable[c];
            immutable eb = v2OffBitsTable[c];
            assert(d >= base && d < base + (1u << eb));
        }
    }
    immutable cMax = v2OffCode(1u << 28);
    assert(cMax == 62);
    assert(v2OffBaseTable[cMax] + (1u << v2OffBitsTable[cMax]) - 1 == (1u << 28));

    // 7-rep state machine checks
    uint[7] reps = zphV2InitialReps; // [1, 4, 8, 16, 32, 64, 128]
    assert(v2UpdateReps(reps, 5, 2, 0) == 8);
    assert(reps == [8, 1, 4, 16, 32, 64, 128]);
    assert(v2UpdateReps(reps, 0, 0, 0) == 1);
    assert(reps == [1, 8, 4, 16, 32, 64, 128]);
    assert(v2UpdateReps(reps, 0, 6, 0) == 1); // clamp 1 - 1 -> 1 (duplicates allowed!)
    assert(reps == [1, 1, 8, 4, 16, 32, 64]);
    assert(v2UpdateReps(reps, 0, 5, 0) == 64);
    assert(reps == [64, 1, 1, 8, 4, 16, 32]);
    assert(v2UpdateReps(reps, 0, 6, 0) == 63);
    assert(reps == [63, 64, 1, 1, 8, 4, 16]);
    assert(v2UpdateReps(reps, 3, 17, 5) == 38); // base(17)=33 + 5
    assert(reps == [38, 63, 64, 1, 1, 8, 4]);
}

@safe unittest
{
    // 3. ctxMap encode/decode & negative validation
    ubyte[256] map = void;
    ubyte[256] back = void;
    ubyte[512] wire = void;
    uint outK = 0;

    foreach (kLog; 1 .. 4)
    {
        // Preset mode (1 byte)
        zphV2PresetCtxMap(kLog, map[]);
        auto w0 = writeV2CtxMap(kLog, map[], wire[]);
        assert(w0.ok && w0.value == 1);
        auto r0 = readV2CtxMap(wire[0 .. w0.value], outK, back[]);
        assert(r0.ok && r0.value == 1 && outK == kLog && back[] == map[]);

        // RLE-friendly mode
        foreach (s; 0 .. 256)
            map[s] = cast(ubyte)((s >> 5) & ((1u << kLog) - 1));
        auto w1 = writeV2CtxMap(kLog, map[], wire[]);
        assert(w1.ok && w1.value < 32 * kLog);
        auto r1 = readV2CtxMap(wire[0 .. w1.value], outK, back[]);
        assert(r1.ok && r1.value == w1.value && outK == kLog && back[] == map[]);

        // Raw-packed mode (alternating every byte)
        foreach (s; 0 .. 256)
            map[s] = cast(ubyte)((s * 3 + 1) & ((1u << kLog) - 1));
        auto w2 = writeV2CtxMap(kLog, map[], wire[]);
        assert(w2.ok && w2.value == 1 + 32 * kLog);
        auto r2 = readV2CtxMap(wire[0 .. w2.value], outK, back[]);
        assert(r2.ok && r2.value == w2.value && outK == kLog && back[] == map[]);
    }

    // Invalid headers and truncated/corrupted RLE payloads
    assert(!readV2CtxMap([], outK, back[]).ok);
    assert(!readV2CtxMap([0x13], outK, back[]).ok); // reserved bit
    assert(!readV2CtxMap([0x00], outK, back[]).ok); // kLog = 0
    assert(!readV2CtxMap([0x0F], outK, back[]).ok); // mode = 3
    // Cluster >= 1 << kLog in RLE
    assert(!readV2CtxMap([0x09, 0x03], outK, back[]).ok); // kLog=1 (maxC=2), c=3
    // RLE truncated at 255 entries
    assert(!readV2CtxMap([0x0B, 0xF8], outK, back[]).ok);
}

@safe unittest
{
    // 4. SIDX footer serialization, anti-DoS, and strict verification
    ubyte[] stream;
    ZphSidxEntry[] expected = [
        ZphSidxEntry(12, 100),
        ZphSidxEntry(20, 250),
    ];
    foreach (e; expected)
    {
        ubyte[] frame = new ubyte[cast(size_t) e.compSize];
        frame[0 .. 4] = zphMagic[];
        stream ~= frame;
    }

    ubyte[128] footerBuf = void;
    auto fw = writeV2SidxFooter(expected, footerBuf[]);
    assert(fw.ok && fw.value >= 28);
    ubyte[] full = stream ~ footerBuf[0 .. fw.value];

    ZphSidxEntry[] decoded;
    ulong dataEnd = 0;
    assert(readV2SidxFooter(full, decoded, dataEnd));
    assert(dataEnd == stream.length && decoded == expected);

    // Corrupted checksum
    full[$ - 10] ^= 1;
    assert(!readV2SidxFooter(full, decoded, dataEnd));
    full[$ - 10] ^= 1;

    // Concatenated frame after SIDX invalidates footer lookup
    ubyte[] concat = full ~ [ubyte(0x5A), ubyte(0x50), ubyte(0x48), ubyte(0xB1),
        ubyte(2), ubyte(0), ubyte(10), ubyte(0xFF)];
    assert(!readV2SidxFooter(concat, decoded, dataEnd));

    // Wrong frame magic inside data
    full[0] = 0x00;
    assert(!readV2SidxFooter(full, decoded, dataEnd));
    full[0] = 0x5A;

    // Huge numFrames DoS attempt rejected before allocation
    ubyte[] dos = full.dup;
    store32LE(dos, dos.length - fw.value + 12, 0x7FFF_FFFFu);
    assert(!readV2SidxFooter(dos, decoded, dataEnd));

    // Truncations must all fail cleanly
    foreach (cut; 0 .. full.length)
    {
        if (cut == stream.length)
            continue;
        assert(!readV2SidxFooter(full[0 .. cut], decoded, dataEnd));
    }
}

@safe unittest
{
    // 5. Exhaustive v2CopyMatch verification across all overlaps (1..48) and lengths (1..96)
    ubyte[256] refBuf = void;
    ubyte[256] testBuf = void;
    foreach (offset; 1 .. 49)
    {
        foreach (len; 1 .. 97)
        {
            enum size_t pos = 64;
            foreach (k; 0 .. pos)
                refBuf[k] = cast(ubyte)((k * 17 + offset) & 0xFF);
            refBuf[pos .. $] = 0xAA;
            testBuf[] = refBuf[];

            foreach (i; 0 .. len)
                refBuf[pos + i] = refBuf[pos - offset + i];

            v2CopyMatch(testBuf[], pos, offset, len);
            assert(testBuf[] == refBuf[]);
        }
    }
}
