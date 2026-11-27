/**
 * Shared probability-table normalization, coding-cost estimation, little-endian
 * helpers, and byte-aligned table descriptions for ZPH v2 (`ZPH_V2_SPEC.md` §5.2).
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_table;

import core.bitop : bsr;

import zipd.compressor.bitreader : BitReader;
import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, noError,
    success, failure;
import zipd.compressor.zph_ans : log2Price;

@safe:

/// Smallest accuracy log supported by ZPH v2 entropy tables.
enum uint zphMinLog = 5;
/// Largest accuracy log supported by ZPH v2 entropy tables.
enum uint zphMaxLog = 12;
/// Maximum number of LUT slots in any ZPH v2 decoder table (16 KiB total at 4 B/slot).
enum uint zphMaxLutEntries = 1u << zphMaxLog;
/// Price unit in 1/256 bit.
enum uint zphPriceOne = 256;

/// Maximum allowed `probLog` for a family of `numTables` tables so the
/// entire LUT fits in 16 KiB of L1d cache. Returns 0 for invalid counts.
uint zphMaxLogForTables(uint numTables) pure nothrow @nogc
{
    switch (numTables)
    {
        case 1: return 12;
        case 2: return 11;
        case 4: return 10;
        case 8: return 9;
        case 16: return 8;
        default: return 0;
    }
}

/// Read little-endian 16-bit integer at `s[p .. p + 2]`.
pragma(inline, true)
ushort load16LE(scope const(ubyte)[] s, size_t p) pure nothrow @nogc
{
    return cast(ushort)(s[p] | (cast(uint) s[p + 1] << 8));
}

/// Read little-endian 32-bit integer at `s[p .. p + 4]`.
pragma(inline, true)
uint load32LE(scope const(ubyte)[] s, size_t p) pure nothrow @nogc
{
    return s[p] | (cast(uint) s[p + 1] << 8)
        | (cast(uint) s[p + 2] << 16) | (cast(uint) s[p + 3] << 24);
}

/// Write little-endian 16-bit integer at `d[p .. p + 2]`.
pragma(inline, true)
void store16LE(scope ubyte[] d, size_t p, ushort v) pure nothrow @nogc
{
    d[p]     = cast(ubyte)(v & 0xFF);
    d[p + 1] = cast(ubyte)(v >> 8);
}

/// Write little-endian 32-bit integer at `d[p .. p + 4]`.
pragma(inline, true)
void store32LE(scope ubyte[] d, size_t p, uint v) pure nothrow @nogc
{
    d[p]     = cast(ubyte)(v & 0xFF);
    d[p + 1] = cast(ubyte)((v >> 8) & 0xFF);
    d[p + 2] = cast(ubyte)((v >> 16) & 0xFF);
    d[p + 3] = cast(ubyte)((v >> 24) & 0xFF);
}

/// Pick a `probLog` in `[zphMinLog, maxLog]` using zstd's heuristic,
/// clamped upward so `1 << probLog >= presentCount`.
uint chooseTableLog(uint maxLog, size_t srcSize, uint maxSymbol,
    uint presentCount) pure nothrow @nogc
{
    if (maxLog < zphMinLog)
        maxLog = zphMinLog;
    if (maxLog > zphMaxLog)
        maxLog = zphMaxLog;
    const minBitsSrc = (srcSize > 0 ? cast(uint) bsr(srcSize) : 0) + 1;
    const minBitsSym = (maxSymbol > 0 ? cast(uint) bsr(maxSymbol) : 0) + 2;
    const minBits = minBitsSrc < minBitsSym ? minBitsSrc : minBitsSym;
    const lg = srcSize > 1 ? cast(uint) bsr(srcSize - 1) : 0;
    const maxBitsSrc = lg > 2 ? lg - 2 : 0;
    uint tl = maxLog;
    if (maxBitsSrc < tl)
        tl = maxBitsSrc;
    if (minBits > tl)
        tl = minBits;
    const minBitsPres = presentCount > 1 ? cast(uint) bsr(presentCount - 1) + 1 : 0;
    if (minBitsPres > tl)
        tl = minBitsPres;
    if (tl < zphMinLog)
        tl = zphMinLog;
    if (tl > maxLog)
        tl = maxLog;
    return tl;
}

// ------------------------------------------------------------------ //
// Fast Count Normalization

/// Normalize `counts[0 .. symbolCount]` (summing to `total`) into
/// `norm[0 .. symbolCount]` so the entries sum to `1 << probLog`, giving
/// every present symbol at least 1 slot via a stack-allocated binary heap.
ErrorInfo normalizeCounts(scope const(uint)[] counts, uint symbolCount,
    size_t total, uint probLog, scope ushort[] norm) pure nothrow @nogc
{
    if (probLog < zphMinLog || probLog > zphMaxLog || symbolCount == 0
        || symbolCount > 256 || counts.length < symbolCount
        || norm.length < symbolCount || total == 0)
        return ErrorInfo(ErrorKind.internal, "invalid ZPH table normalization args");

    const uint M = 1u << probLog;
    uint present = 0;
    uint firstSym = 0;
    foreach (s; 0 .. symbolCount)
    {
        if (counts[s] != 0)
        {
            if (present == 0)
                firstSym = s;
            present++;
        }
    }
    if (present == 0 || present > M)
        return ErrorInfo(ErrorKind.internal, "ZPH alphabet exceeds table size");

    norm[0 .. symbolCount] = 0;
    if (present == 1)
    {
        norm[firstSym] = cast(ushort) M;
        return noError;
    }

    uint sum = 0;
    foreach (s; 0 .. symbolCount)
    {
        const c = counts[s];
        if (c == 0)
            continue;
        uint v = cast(uint)((cast(ulong) c * M + (total >> 1)) / total);
        if (v < 1)
            v = 1;
        if (v > M)
            v = M;
        norm[s] = cast(ushort) v;
        sum += v;
    }
    if (sum == M)
        return noError;

    const bool grow = sum < M;
    bool higher(ubyte a, ubyte b) pure nothrow @nogc @safe
    {
        const ulong na = counts[a];
        const ulong nb = counts[b];
        const ulong da = grow ? 2u * norm[a] + 1u : 2u * norm[a] - 1u;
        const ulong db = grow ? 2u * norm[b] + 1u : 2u * norm[b] - 1u;
        const ulong lhs = na * db;
        const ulong rhs = nb * da;
        if (lhs != rhs)
            return grow ? lhs > rhs : lhs < rhs;
        return a < b;
    }

    ubyte[256] heap;
    size_t hlen = 0;
    foreach (s; 0 .. symbolCount)
    {
        if (norm[s] == 0 || (!grow && norm[s] == 1))
            continue;
        heap[hlen++] = cast(ubyte) s;
    }

    void siftDown(size_t idx) pure nothrow @nogc @safe
    {
        const ubyte item = heap[idx];
        while (true)
        {
            const size_t left = idx * 2 + 1;
            if (left >= hlen)
                break;
            size_t best = left;
            const size_t right = left + 1;
            if (right < hlen && higher(heap[right], heap[left]))
                best = right;
            if (!higher(heap[best], item))
                break;
            heap[idx] = heap[best];
            idx = best;
        }
        heap[idx] = item;
    }

    // Floyd's linear-time heapify.
    if (hlen > 1)
    {
        for (size_t i = hlen / 2; i > 0; i--)
            siftDown(i - 1);
    }

    while (sum != M)
    {
        if (hlen == 0)
            return ErrorInfo(ErrorKind.internal, "ZPH normalization failed");
        const ubyte top = heap[0];
        if (grow)
        {
            norm[top]++;
            sum++;
            siftDown(0);
        }
        else
        {
            norm[top]--;
            sum--;
            if (norm[top] > 1)
                siftDown(0);
            else
            {
                hlen--;
                if (hlen > 0)
                {
                    heap[0] = heap[hlen];
                    siftDown(0);
                }
            }
        }
    }
    return noError;
}

// ------------------------------------------------------------------ //
// Table Description Serialization & Deserialization

private struct BitSink
{
    ubyte[] dst;
    size_t pos;
    ulong acc;
    uint nbits;
    bool overflow;

    void put(uint value, uint n) pure nothrow @nogc scope
    {
        if (n == 0 || overflow)
            return;
        acc |= (cast(ulong) value & ((1UL << n) - 1)) << nbits;
        nbits += n;
        while (nbits >= 8)
        {
            if (pos >= dst.length)
            {
                overflow = true;
                return;
            }
            dst[pos++] = cast(ubyte)(acc & 0xFF);
            acc >>= 8;
            nbits -= 8;
        }
    }

    bool flush() pure nothrow @nogc scope
    {
        if (nbits > 0 && !overflow)
        {
            if (pos >= dst.length)
                overflow = true;
            else
            {
                dst[pos++] = cast(ubyte)(acc & 0xFF);
                acc = 0;
                nbits = 0;
            }
        }
        return !overflow;
    }
}

private ErrorKind writeNormBody(scope ref BitSink bs, scope const(ushort)[] norm,
    uint symbolCount, uint probLog) pure nothrow @nogc
{
    uint rem = 1u << probLog;
    uint sym = 0;
    bool prevZero = false;
    while (rem > 0)
    {
        if (prevZero)
        {
            const uint start = sym;
            while (sym < symbolCount && norm[sym] == 0)
                sym++;
            uint n0 = sym - start;
            while (n0 >= 3)
            {
                bs.put(3, 2);
                n0 -= 3;
            }
            bs.put(n0, 2);
            prevZero = false;
        }
        if (sym >= symbolCount)
            return ErrorKind.internal;
        const uint v = norm[sym++];
        if (v > rem)
            return ErrorKind.internal;
        const uint nb = cast(uint) bsr(rem) + 1;
        const uint threshold = 1u << (nb - 1);
        const uint maxv = (threshold << 1) - (rem + 1);
        if (v < maxv)
        {
            if (nb > 1)
                bs.put(v, nb - 1);
        }
        else
        {
            const uint code = v >= threshold ? v + maxv : v;
            bs.put(code, nb);
        }
        rem -= v;
        prevZero = (v == 0);
    }
    return ErrorKind.none;
}

private bool readPadZero(scope ref BitReader br) pure nothrow @nogc
{
    const remBits = br.bufferedBits();
    if (remBits == 0)
        return true;
    uint pad;
    return br.readBits(remBits, pad) && pad == 0;
}

private ErrorKind readNormBody(scope ref BitReader br, uint maxSymbols,
    uint probLog, scope ushort[] norm, out uint symbolCount,
    out uint nonZeroCount) pure nothrow @nogc
{
    norm[0 .. maxSymbols] = 0;
    uint rem = 1u << probLog;
    uint sym = 0;
    uint nz = 0;
    bool prevZero = false;
    while (rem > 0)
    {
        if (prevZero)
        {
            while (true)
            {
                uint z;
                if (!br.readBits(2, z))
                    return ErrorKind.corruptInput;
                sym += z;
                if (sym > maxSymbols)
                    return ErrorKind.corruptInput;
                if (z != 3)
                    break;
            }
            prevZero = false;
        }
        if (sym >= maxSymbols)
            return ErrorKind.corruptInput;
        const uint nb = cast(uint) bsr(rem) + 1;
        const uint threshold = 1u << (nb - 1);
        const uint maxv = (threshold << 1) - (rem + 1);
        uint low = 0;
        if (nb > 1)
        {
            if (!br.readBits(nb - 1, low))
                return ErrorKind.corruptInput;
        }
        uint v;
        if (low < maxv)
            v = low;
        else
        {
            uint hi;
            if (!br.readBits(1, hi))
                return ErrorKind.corruptInput;
            const uint full = low | (hi << (nb - 1));
            v = full >= threshold ? full - maxv : full;
        }
        if (v > rem)
            return ErrorKind.corruptInput;
        norm[sym++] = cast(ushort) v;
        if (v != 0)
            nz++;
        rem -= v;
        prevZero = (v == 0);
    }
    if (!readPadZero(br))
        return ErrorKind.corruptInput;
    symbolCount = sym;
    nonZeroCount = nz;
    return ErrorKind.none;
}

/// Serialize a 1-table normalized distribution (`>= 2` non-zero symbols
/// summing to `1 << probLog`). Returns bytes written.
Result!size_t writeTableDesc(scope const(ushort)[] norm, uint symbolCount,
    uint probLog, scope ubyte[] dst) pure nothrow @nogc
{
    if (probLog < zphMinLog || probLog > zphMaxLog || symbolCount == 0
        || symbolCount > 256 || norm.length < symbolCount)
        return failure!size_t(ErrorKind.internal, "invalid ZPH table args");

    uint nz = 0;
    uint sum = 0;
    foreach (s; 0 .. symbolCount)
    {
        if (norm[s] != 0)
        {
            nz++;
            sum += norm[s];
        }
    }
    if (nz < 2 || sum != (1u << probLog))
        return failure!size_t(ErrorKind.internal,
            "ZPH table needs >= 2 symbols summing to 1 << probLog");

    BitSink bs;
    bs.dst = dst;
    bs.put(probLog - zphMinLog, 3);
    const ek = writeNormBody(bs, norm, symbolCount, probLog);
    if (ek != ErrorKind.none)
        return failure!size_t(ek, "ZPH norm counts invalid");
    if (!bs.flush())
        return failure!size_t(ErrorKind.internal,
            "ZPH description buffer too small");
    return success(bs.pos);
}

/// Deserialize a 1-table normalized distribution. Requires `>= 2` present
/// symbols and zero padding bits. Returns bytes consumed.
Result!size_t readTableDesc(scope const(ubyte)[] src, uint maxLog,
    uint maxSymbols, scope ushort[] norm, out uint probLog,
    out uint symbolCount) pure nothrow @nogc
{
    if (maxSymbols == 0 || maxSymbols > 256 || norm.length < maxSymbols)
        return failure!size_t(ErrorKind.internal, "invalid ZPH table read args");
    auto br = BitReader(src);
    uint lgBits;
    if (!br.readBits(3, lgBits))
        return failure!size_t(ErrorKind.corruptInput,
            "truncated ZPH table header");
    const uint lg = lgBits + zphMinLog;
    if (lg > maxLog || lg > zphMaxLog)
        return failure!size_t(ErrorKind.corruptInput,
            "ZPH table probLog exceeds limit");
    probLog = lg;
    uint nz;
    const ek = readNormBody(br, maxSymbols, lg, norm, symbolCount, nz);
    if (ek != ErrorKind.none)
        return failure!size_t(ek, "invalid ZPH v2 table description");
    if (nz < 2)
        return failure!size_t(ErrorKind.corruptInput,
            "ZPH table must have at least two symbols");
    return success(br.bytesConsumed);
}

/// Serialize a multi-table family (`norms.length` in `{2, 4, 8}`).
/// Sub-tables with a single non-zero symbol are written via `rleMask`.
Result!size_t writeFamilyDesc(scope const(ushort[256])[] norms,
    uint symbolCount, uint probLog, scope ubyte[] dst) pure nothrow @nogc
{
    const uint nt = cast(uint) norms.length;
    if (nt != 2 && nt != 4 && nt != 8)
        return failure!size_t(ErrorKind.internal, "invalid ZPH family size");
    const uint maxAllowed = zphMaxLogForTables(nt);
    if (maxAllowed == 0 || probLog < zphMinLog || probLog > maxAllowed
        || symbolCount == 0 || symbolCount > 256)
        return failure!size_t(ErrorKind.internal, "invalid ZPH family args");

    const uint M = 1u << probLog;
    ubyte rleMask = 0;
    ubyte[8] rleSyms;
    foreach (t; 0 .. nt)
    {
        uint nz = 0;
        uint sum = 0;
        ubyte sole = 0;
        foreach (s; 0 .. symbolCount)
        {
            const v = norms[t][s];
            if (v != 0)
            {
                nz++;
                sole = cast(ubyte) s;
                sum += v;
            }
        }
        if (nz == 0 || sum != M)
            return failure!size_t(ErrorKind.internal,
                "ZPH family sub-table counts do not sum to 1 << probLog");
        if (nz == 1)
        {
            rleMask |= cast(ubyte)(1u << t);
            rleSyms[t] = sole;
        }
    }

    size_t pos = 0;
    if (dst.length < 2)
        return failure!size_t(ErrorKind.internal,
            "ZPH family buffer too small");
    dst[pos++] = cast(ubyte)(probLog - zphMinLog);
    dst[pos++] = rleMask;
    foreach (t; 0 .. nt)
    {
        if ((rleMask >> t) & 1)
        {
            if (pos >= dst.length)
                return failure!size_t(ErrorKind.internal,
                    "ZPH family buffer too small");
            dst[pos++] = rleSyms[t];
        }
    }
    foreach (t; 0 .. nt)
    {
        if ((rleMask >> t) & 1)
            continue;
        BitSink bs;
        bs.dst = dst[pos .. $];
        const ek = writeNormBody(bs, norms[t][], symbolCount, probLog);
        if (ek != ErrorKind.none)
            return failure!size_t(ek, "ZPH family norm counts invalid");
        if (!bs.flush())
            return failure!size_t(ErrorKind.internal,
                "ZPH family buffer too small");
        pos += bs.pos;
    }
    return success(pos);
}

/// Deserialize a multi-table family (`numTables` in `{2, 4, 8}`).
/// Returns bytes consumed.
Result!size_t readFamilyDesc(scope const(ubyte)[] src, uint numTables,
    uint maxSymbols, scope ushort[256][] norms, out uint probLog,
    out ubyte rleMask, scope ubyte[] rleSyms) pure nothrow @nogc
{
    if (numTables != 2 && numTables != 4 && numTables != 8)
        return failure!size_t(ErrorKind.internal, "invalid ZPH family read count");
    const uint maxAllowed = zphMaxLogForTables(numTables);
    if (maxAllowed == 0 || maxSymbols == 0 || maxSymbols > 256
        || norms.length < numTables || rleSyms.length < numTables)
        return failure!size_t(ErrorKind.internal, "invalid ZPH family read args");
    if (src.length < 2)
        return failure!size_t(ErrorKind.corruptInput,
            "truncated ZPH family header");
    const ubyte hdr = src[0];
    if ((hdr & ~7) != 0)
        return failure!size_t(ErrorKind.corruptInput,
            "reserved bits set in ZPH family header");
    const uint lg = (hdr & 7) + zphMinLog;
    if (lg > maxAllowed)
        return failure!size_t(ErrorKind.corruptInput,
            "ZPH family probLog exceeds limit");
    const ubyte mask = src[1];
    if ((mask & ~((1u << numTables) - 1)) != 0)
        return failure!size_t(ErrorKind.corruptInput,
            "reserved bits set in ZPH rleMask");

    probLog = lg;
    rleMask = mask;
    size_t pos = 2;
    foreach (t; 0 .. numTables)
    {
        if ((mask >> t) & 1)
        {
            if (pos >= src.length)
                return failure!size_t(ErrorKind.corruptInput,
                    "truncated ZPH family RLE symbol");
            const ubyte sym = src[pos++];
            if (sym >= maxSymbols)
                return failure!size_t(ErrorKind.corruptInput,
                    "ZPH family RLE symbol out of range");
            rleSyms[t] = sym;
        }
    }
    foreach (t; 0 .. numTables)
    {
        if ((mask >> t) & 1)
            continue;
        auto br = BitReader(src[pos .. $]);
        uint sc, nz;
        const ek = readNormBody(br, maxSymbols, lg, norms[t][], sc, nz);
        if (ek != ErrorKind.none)
            return failure!size_t(ek, "invalid ZPH v2 family sub-table");
        if (nz < 2)
            return failure!size_t(ErrorKind.corruptInput,
                "ZPH family sub-table must have at least two symbols");
        pos += br.bytesConsumed;
    }
    return success(pos);
}

/// Coded cost in 1/256 bit of `counts[0 .. symbolCount]` under `norm`.
ulong tableCodedCost(scope const(uint)[] counts, uint symbolCount,
    scope const(ushort)[] norm, uint probLog) pure nothrow @nogc
{
    ulong c = 0;
    const uint full = probLog * zphPriceOne;
    foreach (s; 0 .. symbolCount)
    {
        if (counts[s] == 0)
            continue;
        c += cast(ulong) counts[s] * (full - log2Price(norm[s]));
    }
    return c;
}

// ------------------------------------------------------------------ //
// Tests

@safe unittest
{
    // Normalization across probLog 5..12 and various alphabet shapes.
    foreach (uint log; zphMinLog .. zphMaxLog + 1)
    {
        const uint M = 1u << log;
        uint[256] counts;
        ushort[256] norm;
        foreach (uint nsym; [1u, 2u, 16u, 50u, 256u])
        {
            if (nsym > M)
                continue;
            counts[] = 0;
            size_t total = 0;
            foreach (s; 0 .. nsym)
            {
                counts[s] = s == 0 ? 10_000u : 1u + ((s * 37u) % 23u);
                total += counts[s];
            }
            assert(normalizeCounts(counts[], nsym, total, log, norm[]).ok);
            uint sum = 0;
            foreach (s; 0 .. nsym)
            {
                assert(norm[s] >= 1);
                sum += norm[s];
            }
            assert(sum == M);
            // Determinism check.
            ushort[256] norm2;
            assert(normalizeCounts(counts[], nsym, total, log, norm2[]).ok);
            assert(norm[0 .. nsym] == norm2[0 .. nsym]);
        }
    }
}

@safe unittest
{
    // 1-table description round-trips and validation errors.
    ubyte[1024] buf;
    ushort[256] back;
    foreach (uint log; zphMinLog .. zphMaxLog + 1)
    {
        uint[256] counts;
        ushort[256] norm;
        counts[0] = 500;
        counts[17] = 123;
        counts[255] = 1;
        assert(normalizeCounts(counts[], 256, 624, log, norm[]).ok);
        auto w = writeTableDesc(norm[], 256, log, buf[]);
        assert(w.ok);
        uint rlog, rsym;
        auto r = readTableDesc(buf[0 .. w.value], zphMaxLog, 256,
            back[], rlog, rsym);
        assert(r.ok && r.value == w.value && rlog == log && rsym == 256);
        assert(back[] == norm[]);

        foreach (cut; 0 .. w.value)
            assert(!readTableDesc(buf[0 .. cut], zphMaxLog, 256,
                back[], rlog, rsym).ok);
        assert(!readTableDesc(buf[0 .. w.value], log - 1, 256,
            back[], rlog, rsym).ok || log == zphMinLog);
    }

    // Multi-table family descriptions (nt = 2, 4, 8) with mixed RLE and table entries.
    foreach (uint nt; [2u, 4u, 8u])
    {
        const uint maxLog = zphMaxLogForTables(nt);
        const uint M = 1u << maxLog;
        ushort[256][8] fam;
        ushort[256][8] backFam;
        foreach (t; 0 .. nt)
        {
            fam[t][] = 0;
            if (t % 2 == 0)
                fam[t][t * 3] = cast(ushort) M; // RLE
            else
            {
                fam[t][1] = cast(ushort)(M - 5);
                fam[t][10 + t] = 5;
            }
        }
        auto w = writeFamilyDesc(fam[0 .. nt], 64, maxLog, buf[]);
        assert(w.ok);
        uint rlog;
        ubyte rmask;
        ubyte[8] rsyms;
        auto r = readFamilyDesc(buf[0 .. w.value], nt, 64,
            backFam[0 .. nt], rlog, rmask, rsyms[]);
        assert(r.ok && r.value == w.value && rlog == maxLog);
        foreach (t; 0 .. nt)
        {
            if (t % 2 == 0)
            {
                assert(((rmask >> t) & 1) == 1);
                assert(rsyms[t] == cast(ubyte)(t * 3));
            }
            else
            {
                assert(((rmask >> t) & 1) == 0);
                assert(backFam[t][0 .. 64] == fam[t][0 .. 64]);
            }
        }
        // Reserved bits rejected.
        buf[0] ^= 0x08;
        assert(!readFamilyDesc(buf[0 .. w.value], nt, 64,
            backFam[0 .. nt], rlog, rmask, rsyms[]).ok);
        buf[0] ^= 0x08;
        buf[1] ^= 0x80;
        if (nt < 8)
            assert(!readFamilyDesc(buf[0 .. w.value], nt, 64,
                backFam[0 .. nt], rlog, rmask, rsyms[]).ok);
    }

    // Non-zero pad bits in 1-table description rejected.
    ushort[4] two = [16, 16, 0, 0];
    auto tw = writeTableDesc(two[], 2, 5, buf[]);
    assert(tw.ok);
    buf[tw.value - 1] |= 0x80;
    uint lg2, sc2;
    assert(!readTableDesc(buf[0 .. tw.value], 12, 16, back[], lg2, sc2).ok);
}
